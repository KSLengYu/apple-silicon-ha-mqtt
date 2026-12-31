import Cocoa
import Darwin
import Foundation
import Network

// MARK: - Localization

private let isZH: Bool = {
    let lang = Locale.preferredLanguages.first ?? "en"
    return lang.lowercased().hasPrefix("zh")
}()

private func L(_ zh: String, _ en: String) -> String {
    return isZH ? zh : en
}

// MARK: - Profile Configuration

struct AppProfile {
    var configPath: String
    var serviceLabel: String
    var plistPath: String
    var logPath: String
    var statusSocketPath: String
    var menubarLabel: String
    var menubarPlistPath: String

    static func expand(_ path: String) -> String {
        return (path as NSString).expandingTildeInPath
    }

    static func load() -> AppProfile {
        let home = NSHomeDirectory()
        var profile = AppProfile(
            configPath: "\(home)/.config/apple-silicon-ha-mqtt/config.json",
            serviceLabel: "io.github.apple-silicon-ha-mqtt",
            plistPath: "\(home)/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.plist",
            logPath: "\(home)/Library/Logs/apple-silicon-ha-mqtt.log",
            statusSocketPath: "\(home)/.config/apple-silicon-ha-mqtt/status.sock",
            menubarLabel: "io.github.apple-silicon-ha-mqtt.menubar",
            menubarPlistPath: "\(home)/Library/LaunchAgents/io.github.apple-silicon-ha-mqtt.menubar.plist"
        )

        var explicitSocket = false

        // 1. Optional profile override JSON
        let overridePath = "\(home)/.config/apple-silicon-ha-mqtt/menubar-profile.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: overridePath)),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let v = dict["config_path"] as? String, !v.isEmpty { profile.configPath = expand(v) }
            if let v = dict["service_label"] as? String, !v.isEmpty { profile.serviceLabel = v }
            if let v = dict["plist_path"] as? String, !v.isEmpty { profile.plistPath = expand(v) }
            if let v = dict["log_path"] as? String, !v.isEmpty { profile.logPath = expand(v) }
            if let v = dict["status_socket"] as? String, !v.isEmpty {
                profile.statusSocketPath = expand(v)
                explicitSocket = true
            }
            if let v = dict["menubar_label"] as? String, !v.isEmpty { profile.menubarLabel = v }
            if let v = dict["menubar_plist_path"] as? String, !v.isEmpty { profile.menubarPlistPath = expand(v) }
        }

        // 2. Optional Info.plist keys (ASHAProfile*)
        if let info = Bundle.main.infoDictionary {
            if let v = info["ASHAProfileConfigPath"] as? String, !v.isEmpty { profile.configPath = expand(v) }
            if let v = info["ASHAProfileServiceLabel"] as? String, !v.isEmpty { profile.serviceLabel = v }
            if let v = info["ASHAProfilePlistPath"] as? String, !v.isEmpty { profile.plistPath = expand(v) }
            if let v = info["ASHAProfileLogPath"] as? String, !v.isEmpty { profile.logPath = expand(v) }
            if let v = info["ASHAProfileStatusSocket"] as? String, !v.isEmpty {
                profile.statusSocketPath = expand(v)
                explicitSocket = true
            }
        }

        // 3. CLI flags take highest precedence
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            let a = args[i]
            if i + 1 < args.count {
                let val = args[i + 1]
                switch a {
                case "--config": profile.configPath = expand(val); i += 1
                case "--label": profile.serviceLabel = val; i += 1
                case "--plist": profile.plistPath = expand(val); i += 1
                case "--log": profile.logPath = expand(val); i += 1
                case "--status-socket": profile.statusSocketPath = expand(val); explicitSocket = true; i += 1
                default: break
                }
            }
            i += 1
        }

        if !explicitSocket {
            let cfgDir = (profile.configPath as NSString).deletingLastPathComponent
            profile.statusSocketPath = "\(cfgDir)/status.sock"
        }

        return profile
    }
}

// MARK: - Daemon Status & launchctl Helpers

struct DaemonSnapshot {
    var launchdRunning: Bool = false
    var pid: Int = 0
    var rssMB: Double = 0.0
    var deviceName: String = ""
    var deviceId: String = ""
    var baseTopic: String = ""
    var connected: Bool = false
    var activeLink: String = ""
    var activeBroker: String = ""
    var activeReason: String = ""
    var onAC: Bool = true
    var pollInterval: Int = 0
    var entityCount: Int = 0
    var lastPublishTs: Double = 0.0
    var telemetry: [String: Any] = [:]
    var socketReachable: Bool = false
}

enum ShellHelper {
    @discardableResult
    static func run(_ launchPath: String, _ args: [String], timeout: TimeInterval = 8.0) -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return (-2, "", "timeout")
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        return (proc.terminationStatus, out, err)
    }

    static func uid() -> String {
        return String(getuid())
    }

    static func queryLaunchd(label: String) -> (running: Bool, pid: Int, rssMB: Double) {
        let target = "gui/\(uid())/\(label)"
        let (rc, out, _) = run("/bin/launchctl", ["print", target], timeout: 3.0)
        guard rc == 0 else { return (false, 0, 0.0) }
        let isRunning = out.contains("state = running")
        var pid = 0
        if let range = out.range(of: #"\bpid = (\d+)"#, options: .regularExpression) {
            let sub = String(out[range])
            let digits = sub.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            pid = Int(digits) ?? 0
        }
        var rssMB = 0.0
        if pid > 0 {
            let (prc, pout, _) = run("/bin/ps", ["-o", "rss=", "-p", String(pid)], timeout: 2.0)
            if prc == 0 {
                let kb = Double(pout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0.0
                rssMB = kb / 1024.0
            }
        }
        return (isRunning, pid, rssMB)
    }

    static func readUnixStatusSocket(path: String) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = path.utf8CString
        guard utf8.count <= maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            utf8.withUnsafeBytes { src in
                raw.copyBytes(from: src)
            }
        }

        let connRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRC == 0 else { return nil }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
                if data.count > 262_144 { break }
            } else {
                break
            }
        }
        guard !data.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return obj
    }

    static func fetchSnapshot(profile: AppProfile) -> DaemonSnapshot {
        var snap = DaemonSnapshot()
        let l = queryLaunchd(label: profile.serviceLabel)
        snap.launchdRunning = l.running
        snap.pid = l.pid
        snap.rssMB = l.rssMB

        if let json = readUnixStatusSocket(path: profile.statusSocketPath) {
            snap.socketReachable = true
            if let v = json["pid"] as? Int, snap.pid == 0 { snap.pid = v }
            snap.deviceName = json["device_name"] as? String ?? ""
            snap.deviceId = json["device_id"] as? String ?? ""
            snap.baseTopic = json["base_topic"] as? String ?? ""
            snap.connected = json["connected"] as? Bool ?? false
            snap.activeLink = json["active_link"] as? String ?? ""
            snap.activeBroker = json["active_broker"] as? String ?? ""
            snap.activeReason = json["active_reason"] as? String ?? ""
            snap.onAC = json["on_ac"] as? Bool ?? true
            snap.pollInterval = json["poll_interval_s"] as? Int ?? 0
            snap.entityCount = json["entity_count"] as? Int ?? 0
            snap.lastPublishTs = json["last_publish_ts"] as? Double ?? 0.0
            snap.telemetry = json["telemetry"] as? [String: Any] ?? [:]
        }
        return snap
    }

    static func readTail(path: String, maxLines: Int = 200) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else {
            return L("（日志文件尚不存在）", "(Log file does not exist yet)")
        }
        defer { try? fh.close() }
        let fileSize = fh.seekToEndOfFile()
        let readBytes: UInt64 = min(fileSize, 65_536)
        fh.seek(toFileOffset: fileSize - readBytes)
        let data = fh.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return ""
        }
        let lines = text.components(separatedBy: "\n")
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func atomicWriteSecureFile(path: String, data: Data, mode: mode_t = 0o600) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = "\(path).tmp.\(getpid())"
        let fd = Darwin.open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let written = data.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress else { return 0 }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, ptr.advanced(by: total), raw.count - total)
                if n <= 0 { return -1 }
                total += n
            }
            return total
        }
        Darwin.fchmod(fd, mode)
        Darwin.fsync(fd)
        Darwin.close(fd)
        guard written == data.count else {
            Darwin.unlink(tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if Darwin.rename(tmp, path) != 0 {
            let err = errno
            Darwin.unlink(tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }
}

// MARK: - Native MQTT v3.1.1 Connection Tester (Network.framework)

final class MQTTTester {
    private var conn: NWConnection?
    private var finished = false
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "asha.mqtt.tester")

    static func encodeRemainingLength(_ len: Int) -> [UInt8] {
        var x = len
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(x % 128)
            x /= 128
            if x > 0 { byte |= 0x80 }
            out.append(byte)
        } while x > 0
        return out
    }

    static func encodeUTF8(_ s: String) -> [UInt8] {
        let b = Array(s.utf8)
        let len = min(b.count, 65535)
        return [UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)] + Array(b.prefix(len))
    }

    static func buildConnectPacket(clientId: String, username: String, password: String) -> Data {
        var variable: [UInt8] = [0x00, 0x04, 0x4D, 0x51, 0x54, 0x54, 0x04] // MQTT 3.1.1
        var flags: UInt8 = 0x02 // Clean session
        var payload: [UInt8] = encodeUTF8(clientId)
        if !username.isEmpty {
            flags |= 0x80
            payload.append(contentsOf: encodeUTF8(username))
            if !password.isEmpty {
                flags |= 0x40
                payload.append(contentsOf: encodeUTF8(password))
            }
        }
        variable.append(flags)
        variable.append(0x00)
        variable.append(0x1E) // keepalive 30s
        let rem = variable.count + payload.count
        var packet: [UInt8] = [0x10]
        packet.append(contentsOf: encodeRemainingLength(rem))
        packet.append(contentsOf: variable)
        packet.append(contentsOf: payload)
        return Data(packet)
    }

    func test(host: String, port: Int, username: String, password: String, useTLS: Bool, timeout: TimeInterval = 6.0, completion: @escaping (Bool, String) -> Void) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0, port <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            completion(false, L("主机或端口无效", "Invalid host or port"))
            return
        }

        let start = Date()
        let params: NWParameters = useTLS ? NWParameters(tls: NWProtocolTLS.Options()) : NWParameters.tcp
        let connection = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: params)
        self.conn = connection

        let finish: (Bool, String) -> Void = { [weak self] ok, msg in
            guard let self = self else { return }
            self.lock.lock()
            let already = self.finished
            self.finished = true
            self.lock.unlock()
            if already { return }
            connection.cancel()
            DispatchQueue.main.async {
                completion(ok, msg)
            }
        }

        queue.asyncAfter(deadline: .now() + timeout) {
            finish(false, L("连接超时 (6s)", "Connection timed out (6s)"))
        }

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let cid = "asha-test-\(Int.random(in: 1000...9999))"
                let pkt = MQTTTester.buildConnectPacket(clientId: cid, username: username, password: password)
                connection.send(content: pkt, completion: .contentProcessed { sendErr in
                    if let sendErr = sendErr {
                        finish(false, L("发送失败: ", "Send failed: ") + sendErr.localizedDescription)
                        return
                    }
                    connection.receive(minimumIncompleteLength: 4, maximumLength: 16) { data, _, _, recvErr in
                        if let recvErr = recvErr {
                            finish(false, L("接收失败: ", "Receive failed: ") + recvErr.localizedDescription)
                            return
                        }
                        guard let data = data, data.count >= 4 else {
                            finish(false, L("未收到完整 CONNACK", "Incomplete CONNACK response"))
                            return
                        }
                        let bytes = [UInt8](data)
                        guard bytes[0] == 0x20, bytes[1] >= 2 else {
                            finish(false, L("服务端返回的不是 MQTT CONNACK", "Invalid MQTT CONNACK header"))
                            return
                        }
                        let rc = bytes[3]
                        let ms = Int(Date().timeIntervalSince(start) * 1000.0)
                        if rc == 0 {
                            // Politely send DISCONNECT
                            connection.send(content: Data([0xE0, 0x00]), completion: .contentProcessed { _ in
                                finish(true, "CONNACK OK (\(ms) ms)")
                            })
                        } else {
                            let reason: String
                            switch rc {
                            case 1: reason = L("协议版本不支持 (rc=1)", "Unacceptable protocol (rc=1)")
                            case 2: reason = L("Client ID 被拒绝 (rc=2)", "Client ID rejected (rc=2)")
                            case 3: reason = L("服务不可用 (rc=3)", "Broker unavailable (rc=3)")
                            case 4: reason = L("用户名或密码错误 (rc=4)", "Bad username/password (rc=4)")
                            case 5: reason = L("未授权 (rc=5)", "Not authorized (rc=5)")
                            default: reason = "CONNACK rc=\(rc)"
                            }
                            finish(false, reason)
                        }
                    }
                })
            case .failed(let err):
                finish(false, L("连接失败: ", "Connect failed: ") + err.localizedDescription)
            case .waiting(let err):
                // Keep waiting until timeout unless caller cancels; store nothing sensitive
                _ = err
                _ = self
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}

// MARK: - Settings Window Controller (4 Tabs)

private let showSettingsNotification = Notification.Name("io.github.apple-silicon-ha-mqtt.menubar.showSettings")

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let profile: AppProfile
    private var refreshTimer: Timer?
    private var currentConfig: [String: Any] = [:]
    private var controlsDirty = false
    private var activeTester: MQTTTester?

    // Tabs
    private let tabView = NSTabView()

    // Footer
    private let footerStatusLabel = NSTextField(labelWithString: "")

    // Tab 1: Overview & Service
    private let statusDot = NSView()
    private let statusHeadline = NSTextField(labelWithString: "")
    private let statusSubline = NSTextField(labelWithString: "")
    private var metricValues: [String: NSTextField] = [:]
    private let daemonAutostartCheck = NSButton(checkboxWithTitle: L("登录时自动启动后台守护进程", "Start background daemon at login"), target: nil, action: nil)
    private let menubarAutostartCheck = NSButton(checkboxWithTitle: L("登录时自动显示菜单栏图标", "Show menu bar icon at login"), target: nil, action: nil)
    private let startBtn = NSButton(title: L("启动服务", "Start"), target: nil, action: nil)
    private let restartBtn = NSButton(title: L("重启服务", "Restart"), target: nil, action: nil)
    private let stopBtn = NSButton(title: L("停止服务", "Stop"), target: nil, action: nil)
    private let refreshBtn = NSButton(title: L("立即刷新", "Refresh"), target: nil, action: nil)

    // Tab 2: MQTT & Polling
    private let deviceNameField = NSTextField()
    private let deviceIdField = NSTextField()
    private let baseTopicField = NSTextField()
    private let discoveryPrefixField = NSTextField()
    private let languagePopup = NSPopUpButton()
    private let acIntervalField = NSTextField()
    private let batteryIntervalField = NSTextField()
    private let lanProbeField = NSTextField()

    private let primaryNameField = NSTextField()
    private let primaryHostField = NSTextField()
    private let primaryPortField = NSTextField()
    private let primaryUserField = NSTextField()
    private let primaryPassField = NSSecureTextField()
    private let primaryTlsCheck = NSButton(checkboxWithTitle: "TLS", target: nil, action: nil)
    private let primaryTestBtn = NSButton(title: L("测试主链路连接", "Test Primary"), target: nil, action: nil)
    private let primaryTestLabel = NSTextField(labelWithString: "")

    private let fallbackEnableCheck = NSButton(checkboxWithTitle: L("启用备用公网 TLS 链路（离家自动切换）", "Enable fallback TLS broker"), target: nil, action: nil)
    private let fallbackNameField = NSTextField()
    private let fallbackHostField = NSTextField()
    private let fallbackPortField = NSTextField()
    private let fallbackUserField = NSTextField()
    private let fallbackPassField = NSSecureTextField()
    private let fallbackTlsCheck = NSButton(checkboxWithTitle: "TLS", target: nil, action: nil)
    private let fallbackTestBtn = NSButton(title: L("测试备用链路连接", "Test Fallback"), target: nil, action: nil)
    private let fallbackTestLabel = NSTextField(labelWithString: "")

    // Tab 3: Remote Controls
    private var controlChecks: [String: NSButton] = [:]

    // Tab 4: Logs
    private let logTextView = NSTextView()
    private let logFollowCheck = NSButton(checkboxWithTitle: L("自动跟随 (3s)", "Auto-follow (3s)"), target: nil, action: nil)

    init(profile: AppProfile) {
        self.profile = profile
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 630),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.setContentSize(NSSize(width: 700, height: 630))
        win.minSize = NSSize(width: 700, height: 630)
        win.title = L("Apple Silicon HA 遥测设置", "Apple Silicon HA Telemetry")
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        win.delegate = self

        buildUI()
        loadConfigIntoUI()
        refreshSnapshot()
        refreshLogs()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndStartTimer(selectTab index: Int? = nil) {
        if let index = index, index >= 0, index < tabView.numberOfTabViewItems {
            tabView.selectTabViewItem(at: index)
        }
        loadConfigIntoUI()
        refreshSnapshot()
        refreshLogs()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startTimer()
    }

    func windowWillClose(_ notification: Notification) {
        stopTimer()
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self, self.window?.isVisible == true else { return }
            self.refreshSnapshot()
            if self.logFollowCheck.state == .on {
                self.refreshLogs()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
    }

    private func stopTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: UI Construction

    private func buildUI() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        tabView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(tabView)

        let footerBar = NSView()
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(footerBar)

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(sep)

        // Footer buttons
        footerStatusLabel.font = NSFont.systemFont(ofSize: 11)
        footerStatusLabel.textColor = .secondaryLabelColor
        footerStatusLabel.lineBreakMode = .byTruncatingTail
        footerStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        let openDirBtn = NSButton(title: L("打开配置目录", "Open Config Folder"), target: self, action: #selector(openConfigFolder))
        openDirBtn.translatesAutoresizingMaskIntoConstraints = false
        let saveOnlyBtn = NSButton(title: L("仅保存配置", "Save Only"), target: self, action: #selector(saveOnlyClicked))
        saveOnlyBtn.translatesAutoresizingMaskIntoConstraints = false
        let saveRestartBtn = NSButton(title: L("保存并重启服务", "Save & Restart"), target: self, action: #selector(saveAndRestartClicked))
        saveRestartBtn.bezelStyle = .rounded
        saveRestartBtn.keyEquivalent = "\r"
        saveRestartBtn.translatesAutoresizingMaskIntoConstraints = false

        footerBar.addSubview(footerStatusLabel)
        footerBar.addSubview(openDirBtn)
        footerBar.addSubview(saveOnlyBtn)
        footerBar.addSubview(saveRestartBtn)

        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: sep.topAnchor, constant: -8),

            sep.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            sep.bottomAnchor.constraint(equalTo: footerBar.topAnchor),

            footerBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            footerBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            footerBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            footerBar.heightAnchor.constraint(equalToConstant: 32),

            footerStatusLabel.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor),
            footerStatusLabel.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            footerStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: openDirBtn.leadingAnchor, constant: -10),

            saveRestartBtn.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor),
            saveRestartBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),

            saveOnlyBtn.trailingAnchor.constraint(equalTo: saveRestartBtn.leadingAnchor, constant: -8),
            saveOnlyBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),

            openDirBtn.trailingAnchor.constraint(equalTo: saveOnlyBtn.leadingAnchor, constant: -8),
            openDirBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
        ])

        let tab1 = NSTabViewItem(identifier: "overview")
        tab1.label = L("总览与服务", "Overview")
        tab1.view = buildOverviewTab()
        tabView.addTabViewItem(tab1)

        let tab2 = NSTabViewItem(identifier: "mqtt")
        tab2.label = L("MQTT 与采样", "MQTT & Polling")
        tab2.view = buildMQTTTab()
        tabView.addTabViewItem(tab2)

        let tab3 = NSTabViewItem(identifier: "controls")
        tab3.label = L("远程控制", "Controls")
        tab3.view = buildControlsTab()
        tabView.addTabViewItem(tab3)

        let tab4 = NSTabViewItem(identifier: "logs")
        tab4.label = L("运行日志", "Logs")
        tab4.view = buildLogsTab()
        tabView.addTabViewItem(tab4)
    }

    private func makeCard(title: String, key: String) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.borderColor = NSColor.separatorColor.withAlphaComponent(0.55)
        box.fillColor = NSColor.controlBackgroundColor
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false

        let t = NSTextField(labelWithString: title)
        t.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        t.textColor = .secondaryLabelColor
        t.translatesAutoresizingMaskIntoConstraints = false

        let v = NSTextField(labelWithString: "--")
        v.font = NSFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold)
        v.textColor = .labelColor
        v.lineBreakMode = .byTruncatingTail
        v.translatesAutoresizingMaskIntoConstraints = false

        metricValues[key] = v

        guard let wrap = box.contentView else { return box }
        wrap.addSubview(t)
        wrap.addSubview(v)

        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 78),
            t.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 12),
            t.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            t.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
            v.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 8),
            v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            v.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
        ])
        return box
    }

    private func buildOverviewTab() -> NSView {
        let root = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
        ])

        // Status Banner
        let banner = NSBox()
        banner.boxType = .custom
        banner.cornerRadius = 10
        banner.borderWidth = 1
        banner.borderColor = NSColor.separatorColor.withAlphaComponent(0.6)
        banner.fillColor = NSColor.controlBackgroundColor
        banner.contentViewMargins = .zero
        banner.translatesAutoresizingMaskIntoConstraints = false

        let bannerInner = banner.contentView!

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 6
        statusDot.layer?.backgroundColor = NSColor.systemGray.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        statusHeadline.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        statusHeadline.translatesAutoresizingMaskIntoConstraints = false

        statusSubline.font = NSFont.systemFont(ofSize: 11.5)
        statusSubline.textColor = .secondaryLabelColor
        statusSubline.lineBreakMode = .byTruncatingMiddle
        statusSubline.translatesAutoresizingMaskIntoConstraints = false

        bannerInner.addSubview(statusDot)
        bannerInner.addSubview(statusHeadline)
        bannerInner.addSubview(statusSubline)

        stack.addArrangedSubview(banner)

        NSLayoutConstraint.activate([
            banner.heightAnchor.constraint(equalToConstant: 70),
            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusDot.leadingAnchor.constraint(equalTo: bannerInner.leadingAnchor, constant: 16),
            statusDot.centerYAnchor.constraint(equalTo: bannerInner.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 12),
            statusDot.heightAnchor.constraint(equalToConstant: 12),

            statusHeadline.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 12),
            statusHeadline.topAnchor.constraint(equalTo: bannerInner.topAnchor, constant: 14),
            statusHeadline.trailingAnchor.constraint(equalTo: bannerInner.trailingAnchor, constant: -16),

            statusSubline.leadingAnchor.constraint(equalTo: statusHeadline.leadingAnchor),
            statusSubline.topAnchor.constraint(equalTo: statusHeadline.bottomAnchor, constant: 4),
            statusSubline.trailingAnchor.constraint(equalTo: bannerInner.trailingAnchor, constant: -16),
        ])

        // 2x4 Telemetry Grid
        let row1 = NSStackView(views: [
            makeCard(title: L("CPU 负载", "CPU Load"), key: "cpu_load"),
            makeCard(title: L("GPU 负载", "GPU Load"), key: "gpu_load"),
            makeCard(title: L("CPU 温度", "CPU Temp"), key: "cpu_temp"),
            makeCard(title: L("GPU 温度", "GPU Temp"), key: "gpu_temp"),
        ])
        let row2 = NSStackView(views: [
            makeCard(title: L("整机功耗", "System Power"), key: "system_power"),
            makeCard(title: L("CPU / GPU 功耗", "CPU / GPU Power"), key: "chip_power"),
            makeCard(title: L("风扇 / 内存", "Fan / Memory"), key: "fan_mem"),
            makeCard(title: L("电池 / 电源", "Battery / Power"), key: "battery"),
        ])
        for r in [row1, row2] {
            r.orientation = .horizontal
            r.distribution = .fillEqually
            r.spacing = 10
            r.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Service buttons
        startBtn.target = self; startBtn.action = #selector(startServiceClicked)
        restartBtn.target = self; restartBtn.action = #selector(restartServiceClicked)
        stopBtn.target = self; stopBtn.action = #selector(stopServiceClicked)
        refreshBtn.target = self; refreshBtn.action = #selector(refreshClicked)

        let btnRow = NSStackView(views: [startBtn, restartBtn, stopBtn, refreshBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 10
        stack.addArrangedSubview(btnRow)

        // Autostart box
        let autoBox = NSBox()
        autoBox.title = L("开机自启动", "Launch at Login")
        autoBox.translatesAutoresizingMaskIntoConstraints = false
        let autoStack = NSStackView()
        autoStack.orientation = .vertical
        autoStack.alignment = .leading
        autoStack.spacing = 10
        autoStack.translatesAutoresizingMaskIntoConstraints = false

        daemonAutostartCheck.target = self
        daemonAutostartCheck.action = #selector(daemonAutostartToggled)
        menubarAutostartCheck.target = self
        menubarAutostartCheck.action = #selector(menubarAutostartToggled)
        autoStack.addArrangedSubview(daemonAutostartCheck)
        autoStack.addArrangedSubview(menubarAutostartCheck)

        let note = NSTextField(labelWithString: L(
            "说明：退出菜单栏图标不会停止后台 launchd 守护进程；配置文件权限保持 0600。",
            "Note: Quitting the menu bar icon keeps the background launchd daemon running. Config file stays chmod 0600."
        ))
        note.font = NSFont.systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        autoStack.addArrangedSubview(note)

        let autoWrap = autoBox.contentView!
        autoWrap.addSubview(autoStack)
        NSLayoutConstraint.activate([
            autoStack.topAnchor.constraint(equalTo: autoWrap.topAnchor, constant: 8),
            autoStack.leadingAnchor.constraint(equalTo: autoWrap.leadingAnchor, constant: 10),
            autoStack.trailingAnchor.constraint(equalTo: autoWrap.trailingAnchor, constant: -10),
            autoStack.bottomAnchor.constraint(equalTo: autoWrap.bottomAnchor, constant: -8),
        ])
        stack.addArrangedSubview(autoBox)
        autoBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Local path info
        let pathInfo = NSTextField(wrappingLabelWithString:
            "\(L("配置", "Config")): \(profile.configPath)\n" +
            "\(L("服务", "Service")): \(profile.serviceLabel)\n" +
            "\(L("日志", "Log")): \(profile.logPath)"
        )
        pathInfo.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        pathInfo.textColor = .tertiaryLabelColor
        pathInfo.isSelectable = true
        pathInfo.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(pathInfo)
        pathInfo.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        return root
    }

    private func makeLabel(_ text: String, width: CGFloat = 104) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: 12)
        lbl.alignment = .right
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.widthAnchor.constraint(equalToConstant: width).isActive = true
        return lbl
    }

    private func buildMQTTTab() -> NSView {
        let root = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
        ])

        // Device & Intervals Box
        let devBox = NSBox()
        devBox.title = L("设备与采样间隔", "Device & Polling Intervals")
        devBox.translatesAutoresizingMaskIntoConstraints = false
        let devWrap = devBox.contentView!

        languagePopup.addItems(withTitles: [L("自动 / 保持现有", "Auto / Keep"), "zh", "en"])
        for f in [deviceNameField, deviceIdField, baseTopicField, discoveryPrefixField, acIntervalField, batteryIntervalField, lanProbeField] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.font = NSFont.systemFont(ofSize: 12)
        }
        deviceNameField.placeholderString = L("留空则自动识别", "Auto if empty")
        deviceIdField.placeholderString = L("留空则自动生成", "Auto if empty")
        baseTopicField.placeholderString = "mac_example"
        discoveryPrefixField.placeholderString = "homeassistant"

        let rA = NSStackView(views: [makeLabel(L("设备名称", "Device Name"), width: 80), deviceNameField, makeLabel(L("语言", "Language"), width: 48), languagePopup])
        let rB = NSStackView(views: [makeLabel("base_topic", width: 80), baseTopicField, makeLabel("device_id", width: 68), deviceIdField])
        let rC = NSStackView(views: [
            makeLabel(L("插电间隔(s)", "AC (s)"), width: 80), acIntervalField,
            makeLabel(L("电池间隔(s)", "Battery (s)"), width: 76), batteryIntervalField,
            makeLabel(L("LAN探测(s)", "Probe (s)"), width: 76), lanProbeField,
            NSView(),
        ])
        for r in [rA, rB, rC] {
            r.orientation = .horizontal
            r.spacing = 8
            r.translatesAutoresizingMaskIntoConstraints = false
        }
        baseTopicField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        deviceIdField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        deviceNameField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        baseTopicField.widthAnchor.constraint(equalTo: deviceIdField.widthAnchor).isActive = true
        languagePopup.widthAnchor.constraint(equalToConstant: 140).isActive = true
        acIntervalField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        batteryIntervalField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        lanProbeField.widthAnchor.constraint(equalToConstant: 64).isActive = true

        let devStack = NSStackView(views: [rA, rB, rC])
        devStack.orientation = .vertical
        devStack.alignment = .leading
        devStack.spacing = 7
        devStack.translatesAutoresizingMaskIntoConstraints = false
        devWrap.addSubview(devStack)
        NSLayoutConstraint.activate([
            devStack.topAnchor.constraint(equalTo: devWrap.topAnchor, constant: 6),
            devStack.leadingAnchor.constraint(equalTo: devWrap.leadingAnchor, constant: 8),
            devStack.trailingAnchor.constraint(equalTo: devWrap.trailingAnchor, constant: -8),
            devStack.bottomAnchor.constraint(equalTo: devWrap.bottomAnchor, constant: -6),
            rA.widthAnchor.constraint(equalTo: devStack.widthAnchor),
            rB.widthAnchor.constraint(equalTo: devStack.widthAnchor),
            rC.widthAnchor.constraint(equalTo: devStack.widthAnchor),
        ])
        stack.addArrangedSubview(devBox)
        devBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Primary Broker Box
        let primBox = buildBrokerBox(
            title: L("主链路 MQTT（局域网 LAN）", "Primary MQTT Broker (LAN)"),
            toggle: nil,
            nameField: primaryNameField,
            hostField: primaryHostField,
            portField: primaryPortField,
            userField: primaryUserField,
            passField: primaryPassField,
            tlsCheck: primaryTlsCheck,
            testBtn: primaryTestBtn,
            testAction: #selector(testPrimaryClicked),
            testLabel: primaryTestLabel
        )
        stack.addArrangedSubview(primBox)
        primBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Fallback Broker Box
        fallbackEnableCheck.target = self
        fallbackEnableCheck.action = #selector(fallbackToggleChanged)
        let fbBox = buildBrokerBox(
            title: L("备用链路 MQTT（公网 TLS）", "Fallback MQTT Broker (Cloud TLS)"),
            toggle: fallbackEnableCheck,
            nameField: fallbackNameField,
            hostField: fallbackHostField,
            portField: fallbackPortField,
            userField: fallbackUserField,
            passField: fallbackPassField,
            tlsCheck: fallbackTlsCheck,
            testBtn: fallbackTestBtn,
            testAction: #selector(testFallbackClicked),
            testLabel: fallbackTestLabel
        )
        stack.addArrangedSubview(fbBox)
        fbBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        return root
    }

    private func buildBrokerBox(
        title: String,
        toggle: NSButton?,
        nameField: NSTextField,
        hostField: NSTextField,
        portField: NSTextField,
        userField: NSTextField,
        passField: NSSecureTextField,
        tlsCheck: NSButton,
        testBtn: NSButton,
        testAction: Selector,
        testLabel: NSTextField
    ) -> NSBox {
        let box = NSBox()
        box.title = title
        box.translatesAutoresizingMaskIntoConstraints = false
        let wrap = box.contentView!

        let vStack = NSStackView()
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 7
        vStack.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(vStack)

        if let toggle = toggle {
            vStack.addArrangedSubview(toggle)
        }

        hostField.placeholderString = "homeassistant.local"
        portField.placeholderString = "1883"
        nameField.placeholderString = "LAN"
        userField.placeholderString = L("用户名", "username")
        passField.placeholderString = L("密码", "password")

        let row1 = NSStackView(views: [
            makeLabel(L("名称", "Name"), width: 56), nameField,
            makeLabel(L("主机", "Host"), width: 42), hostField,
            makeLabel(L("端口", "Port"), width: 40), portField,
            tlsCheck,
        ])
        row1.orientation = .horizontal
        row1.spacing = 6
        nameField.widthAnchor.constraint(equalToConstant: 72).isActive = true
        portField.widthAnchor.constraint(equalToConstant: 62).isActive = true

        let row2 = NSStackView(views: [
            makeLabel(L("用户名", "User"), width: 56), userField,
            makeLabel(L("密码", "Pass"), width: 42), passField,
        ])
        row2.orientation = .horizontal
        row2.spacing = 6
        userField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        passField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        userField.widthAnchor.constraint(equalTo: passField.widthAnchor).isActive = true
        hostField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        testBtn.target = self
        testBtn.action = testAction
        testLabel.font = NSFont.systemFont(ofSize: 11.5)
        testLabel.textColor = .secondaryLabelColor
        testLabel.lineBreakMode = .byTruncatingTail

        let row3 = NSStackView(views: [testBtn, testLabel])
        row3.orientation = .horizontal
        row3.spacing = 10

        vStack.addArrangedSubview(row1)
        vStack.addArrangedSubview(row2)
        vStack.addArrangedSubview(row3)

        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 6),
            vStack.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 8),
            vStack.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -8),
            vStack.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -6),
            row1.widthAnchor.constraint(equalTo: vStack.widthAnchor),
            row2.widthAnchor.constraint(equalTo: vStack.widthAnchor),
            row3.widthAnchor.constraint(equalTo: vStack.widthAnchor),
        ])
        return box
    }

    private func buildControlsTab() -> NSView {
        let root = NSView()
        let box = NSBox()
        box.title = L("Home Assistant 远程控制实体开关", "Home Assistant Remote Control Entities")
        box.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(box)

        let wrap = box.contentView!

        let items: [(String, String)] = [
            ("brightness", L("内屏亮度滑块 (brightness)", "Display brightness slider (brightness)")),
            ("volume", L("系统音量滑块 (volume)", "System volume slider (volume)")),
            ("mute", L("静音开关 (mute)", "Mute switch (mute)")),
            ("low_power_mode", L("低电量模式开关 (low_power_mode，需 sudoers)", "Low Power Mode switch (requires sudoers)")),
            ("display_sleep", L("立即息屏按钮 (display_sleep)", "Display sleep button (display_sleep)")),
            ("lock_screen", L("立即锁屏按钮 (lock_screen)", "Lock screen button (lock_screen)")),
            ("sleep", L("立即休眠按钮 (sleep)", "Sleep button (sleep)")),
            ("restart", L("立即重启按钮 (restart，可选 sudoers)", "Restart button (restart, optional sudoers)")),
            ("shutdown", L("立即关机按钮 (shutdown，可选 sudoers)", "Shut down button (shutdown, optional sudoers)")),
        ]

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 11
        stack.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(stack)

        for (key, title) in items {
            let cb = NSButton(checkboxWithTitle: title, target: self, action: #selector(controlCheckChanged))
            cb.font = NSFont.systemFont(ofSize: 12.5)
            controlChecks[key] = cb
            stack.addArrangedSubview(cb)
        }

        let hint = NSTextField(wrappingLabelWithString: L(
            "提示：默认仅在本地配置已包含 controls 字段，或你在此页修改过勾选状态时才会写入 controls 字段，避免污染极简配置。\n低电量模式、免交互重启/关机可在 /etc/sudoers.d/ 配置 pmset 与 shutdown 白名单（详见 README）。",
            "Note: The controls object is only written if your config already contains it or after you toggle a checkbox here.\nFor passwordless low_power_mode / restart / shutdown, configure /etc/sudoers.d/ as documented in README."
        ))
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hint)

        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            box.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            box.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            stack.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -14),

            hint.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 14),
            hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            hint.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
        ])

        return root
    }

    private func buildLogsTab() -> NSView {
        let root = NSView()

        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.spacing = 10
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let refreshLogBtn = NSButton(title: L("刷新日志", "Refresh"), target: self, action: #selector(refreshLogsClicked))
        let revealLogBtn = NSButton(title: L("在访达中显示日志", "Reveal in Finder"), target: self, action: #selector(revealLogClicked))
        logFollowCheck.state = .on
        toolbar.addArrangedSubview(refreshLogBtn)
        toolbar.addArrangedSubview(revealLogBtn)
        toolbar.addArrangedSubview(logFollowCheck)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        logTextView.textColor = .labelColor
        logTextView.backgroundColor = .textBackgroundColor
        logTextView.minSize = NSSize(width: 0, height: 0)
        logTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        logTextView.isVerticallyResizable = true
        logTextView.isHorizontallyResizable = true
        logTextView.textContainer?.widthTracksTextView = false
        logTextView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = logTextView

        root.addSubview(toolbar)
        root.addSubview(scroll)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])

        return root
    }

    // MARK: Data Binding

    private func loadConfigIntoUI() {
        controlsDirty = false
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: profile.configPath)),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            currentConfig = [:]
            footerStatusLabel.stringValue = L("未找到配置文件，保存时将创建新文件", "Config file not found; will create on save")
            updateFallbackEnabledState()
            return
        }
        currentConfig = dict
        deviceNameField.stringValue = dict["device_name"] as? String ?? ""
        deviceIdField.stringValue = dict["device_id"] as? String ?? ""
        baseTopicField.stringValue = dict["base_topic"] as? String ?? ""
        discoveryPrefixField.stringValue = dict["discovery_prefix"] as? String ?? "homeassistant"

        if let lang = dict["language"] as? String {
            if lang.lowercased().hasPrefix("zh") { languagePopup.selectItem(at: 1) }
            else if lang.lowercased().hasPrefix("en") { languagePopup.selectItem(at: 2) }
            else { languagePopup.selectItem(at: 0) }
        } else {
            languagePopup.selectItem(at: 0)
        }

        acIntervalField.stringValue = String(describing: dict["ac_interval"] ?? 5)
        batteryIntervalField.stringValue = String(describing: dict["battery_interval"] ?? 25)
        lanProbeField.stringValue = String(describing: dict["lan_probe_interval"] ?? 60)

        let p = dict["primary"] as? [String: Any] ?? [:]
        primaryNameField.stringValue = p["name"] as? String ?? "LAN"
        primaryHostField.stringValue = p["host"] as? String ?? ""
        primaryPortField.stringValue = String(describing: p["port"] ?? 1883)
        primaryUserField.stringValue = p["username"] as? String ?? ""
        primaryPassField.stringValue = p["password"] as? String ?? ""
        primaryTlsCheck.state = (p["tls"] as? Bool ?? false) ? .on : .off

        if let fb = dict["fallback"] as? [String: Any], !(fb["host"] as? String ?? "").isEmpty {
            fallbackEnableCheck.state = .on
            fallbackNameField.stringValue = fb["name"] as? String ?? "Cloud"
            fallbackHostField.stringValue = fb["host"] as? String ?? ""
            fallbackPortField.stringValue = String(describing: fb["port"] ?? 8883)
            fallbackUserField.stringValue = fb["username"] as? String ?? ""
            fallbackPassField.stringValue = fb["password"] as? String ?? ""
            fallbackTlsCheck.state = (fb["tls"] as? Bool ?? true) ? .on : .off
        } else {
            fallbackEnableCheck.state = .off
            fallbackNameField.stringValue = "Cloud"
            fallbackHostField.stringValue = ""
            fallbackPortField.stringValue = "8883"
            fallbackUserField.stringValue = ""
            fallbackPassField.stringValue = ""
            fallbackTlsCheck.state = .on
        }
        updateFallbackEnabledState()

        let defaults: [String: Bool] = [
            "brightness": true,
            "volume": true,
            "mute": true,
            "low_power_mode": false,
            "display_sleep": true,
            "lock_screen": true,
            "sleep": true,
            "restart": false,
            "shutdown": false,
        ]
        let ctrl = dict["controls"] as? [String: Any] ?? [:]
        for (k, cb) in controlChecks {
            let val = (ctrl[k] as? Bool) ?? (defaults[k] ?? false)
            cb.state = val ? .on : .off
        }

        // Autostart states
        daemonAutostartCheck.state = isPlistRunAtLoad(profile.plistPath) ? .on : .off
        menubarAutostartCheck.state = FileManager.default.fileExists(atPath: profile.menubarPlistPath) ? .on : .off
    }

    private func isPlistRunAtLoad(_ path: String) -> Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return false
        }
        return (plist["RunAtLoad"] as? Bool) == true
    }

    private func updateFallbackEnabledState() {
        let on = (fallbackEnableCheck.state == .on)
        for v in [fallbackNameField, fallbackHostField, fallbackPortField, fallbackUserField, fallbackPassField] {
            v.isEnabled = on
        }
        fallbackTlsCheck.isEnabled = on
        fallbackTestBtn.isEnabled = on
    }

    private func fmtNum(_ v: Any?, digits: Int = 1, suffix: String = "") -> String {
        if let d = v as? Double { return String(format: "%.\(digits)f%@", d, suffix) }
        if let i = v as? Int { return "\(i)\(suffix)" }
        if let n = v as? NSNumber { return String(format: "%.\(digits)f%@", n.doubleValue, suffix) }
        return "--"
    }

    private func refreshSnapshot() {
        let prof = self.profile
        DispatchQueue.global(qos: .utility).async {
            let snap = ShellHelper.fetchSnapshot(profile: prof)
            DispatchQueue.main.async { [weak self] in
                self?.applySnapshot(snap)
            }
        }
    }

    private func applySnapshot(_ s: DaemonSnapshot) {
        if s.launchdRunning {
            let ok = s.socketReachable ? s.connected : true
            statusDot.layer?.backgroundColor = (ok ? NSColor.systemGreen : NSColor.systemOrange).cgColor
            let linkText = s.activeLink.isEmpty ? L("运行中", "Running") : s.activeLink
            statusHeadline.stringValue = s.socketReachable
                ? (s.connected ? L("运行中 · 已连接 (\(linkText))", "Running · Connected (\(linkText))")
                               : L("运行中 · 等待 MQTT 连接", "Running · Waiting for MQTT"))
                : L("后台服务运行中", "Background daemon running")
            var parts: [String] = []
            if s.pid > 0 { parts.append("PID \(s.pid)") }
            if s.rssMB > 0 { parts.append(String(format: "%.1f MB", s.rssMB)) }
            if s.entityCount > 0 { parts.append("\(s.entityCount) \(L("实体", "entities"))") }
            if s.pollInterval > 0 { parts.append("\(s.onAC ? L("插电", "AC") : L("电池", "Battery")) \(s.pollInterval)s") }
            if s.lastPublishTs > 0 {
                let df = DateFormatter()
                df.dateFormat = "HH:mm:ss"
                parts.append("\(L("更新", "Updated")) \(df.string(from: Date(timeIntervalSince1970: s.lastPublishTs)))")
            }
            if !s.socketReachable {
                parts.append(L("未检测到 status.sock", "No status.sock"))
            }
            statusSubline.stringValue = parts.joined(separator: "  ·  ")
        } else {
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            statusHeadline.stringValue = L("后台服务未运行", "Background daemon stopped")
            statusSubline.stringValue = profile.serviceLabel
        }

        let t = s.telemetry
        metricValues["cpu_load"]?.stringValue = fmtNum(t["cpu_load"], digits: 1, suffix: "%")
        metricValues["gpu_load"]?.stringValue = fmtNum(t["gpu_load"], digits: 0, suffix: "%")
        metricValues["cpu_temp"]?.stringValue = fmtNum(t["cpu_temp"], digits: 1, suffix: " °C")
        metricValues["gpu_temp"]?.stringValue = fmtNum(t["gpu_temp"], digits: 1, suffix: " °C")
        metricValues["system_power"]?.stringValue = fmtNum(t["system_power"], digits: 1, suffix: " W")

        let cp = fmtNum(t["cpu_power"], digits: 1, suffix: "")
        let gp = fmtNum(t["gpu_power"], digits: 1, suffix: "")
        metricValues["chip_power"]?.stringValue = "\(cp) / \(gp) W"

        let mem = fmtNum(t["memory_usage"], digits: 0, suffix: "%")
        if let fan = t["fan_rpm"] as? NSNumber, fan.intValue >= 0, t["fan_rpm"] != nil {
            metricValues["fan_mem"]?.stringValue = "\(fan.intValue) · \(mem)"
        } else {
            metricValues["fan_mem"]?.stringValue = mem
        }

        if let bat = t["battery_level"] as? NSNumber {
            let ps = (t["external_connected"] as? Bool ?? s.onAC) ? L("插电", "AC") : L("电池", "Bat")
            metricValues["battery"]?.stringValue = "\(bat.intValue)% \(ps)"
        } else {
            metricValues["battery"]?.stringValue = s.socketReachable ? L("台式供电", "AC") : "--"
        }
    }

    private func refreshLogs() {
        let logPath = profile.logPath
        DispatchQueue.global(qos: .utility).async {
            let tail = ShellHelper.readTail(path: logPath, maxLines: 200)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.logTextView.string = tail
                let len = (self.logTextView.string as NSString).length
                self.logTextView.scrollRangeToVisible(NSRange(location: len, length: 0))
            }
        }
    }

    // MARK: Actions

    @objc private func fallbackToggleChanged() {
        updateFallbackEnabledState()
    }

    @objc private func controlCheckChanged() {
        controlsDirty = true
    }

    @objc private func refreshClicked() {
        refreshSnapshot()
        refreshLogs()
    }

    @objc private func refreshLogsClicked() {
        refreshLogs()
    }

    @objc private func revealLogClicked() {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: profile.logPath)])
    }

    @objc private func openConfigFolder() {
        let dir = (profile.configPath as NSString).deletingLastPathComponent
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    private func runServiceAction(_ label: String, _ args: [String], doneMsg: String) {
        footerStatusLabel.stringValue = label
        DispatchQueue.global(qos: .userInitiated).async {
            let (rc, _, err) = ShellHelper.run("/bin/launchctl", args, timeout: 10.0)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if rc == 0 {
                    self.footerStatusLabel.stringValue = doneMsg
                } else {
                    self.footerStatusLabel.stringValue = "launchctl rc=\(rc) \(err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))"
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.refreshSnapshot()
                    self?.refreshLogs()
                }
            }
        }
    }

    @objc private func startServiceClicked() {
        let uid = ShellHelper.uid()
        let target = "gui/\(uid)/\(profile.serviceLabel)"
        let (rc, _, _) = ShellHelper.run("/bin/launchctl", ["print", target], timeout: 3.0)
        if rc == 0 {
            runServiceAction(L("正在启动服务…", "Starting service…"), ["kickstart", "-k", target], doneMsg: L("服务已启动", "Service started"))
        } else {
            runServiceAction(L("正在加载并启动服务…", "Bootstrapping service…"), ["bootstrap", "gui/\(uid)", profile.plistPath], doneMsg: L("服务已加载", "Service bootstrapped"))
        }
    }

    @objc private func restartServiceClicked() {
        let uid = ShellHelper.uid()
        let target = "gui/\(uid)/\(profile.serviceLabel)"
        runServiceAction(L("正在重启服务…", "Restarting service…"), ["kickstart", "-k", target], doneMsg: L("服务已重启", "Service restarted"))
    }

    @objc private func stopServiceClicked() {
        let uid = ShellHelper.uid()
        let target = "gui/\(uid)/\(profile.serviceLabel)"
        runServiceAction(L("正在停止服务…", "Stopping service…"), ["bootout", target], doneMsg: L("服务已停止", "Service stopped"))
    }

    @objc private func daemonAutostartToggled() {
        let want = (daemonAutostartCheck.state == .on)
        guard FileManager.default.fileExists(atPath: profile.plistPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: profile.plistPath)),
              var plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            footerStatusLabel.stringValue = L("未找到后台 plist 文件", "Daemon plist not found")
            daemonAutostartCheck.state = want ? .off : .on
            return
        }
        plist["RunAtLoad"] = want
        do {
            let out = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try ShellHelper.atomicWriteSecureFile(path: profile.plistPath, data: out, mode: 0o644)
            footerStatusLabel.stringValue = want ? L("已开启后台开机自启", "Daemon autostart enabled") : L("已关闭后台开机自启", "Daemon autostart disabled")
        } catch {
            footerStatusLabel.stringValue = L("更新 plist 失败: ", "Failed to update plist: ") + error.localizedDescription
            daemonAutostartCheck.state = want ? .off : .on
        }
    }

    @objc private func menubarAutostartToggled() {
        let want = (menubarAutostartCheck.state == .on)
        let uid = ShellHelper.uid()
        if want {
            let execPath = Bundle.main.executablePath ?? ""
            guard !execPath.isEmpty else {
                menubarAutostartCheck.state = .off
                return
            }
            let plistDict: [String: Any] = [
                "Label": profile.menubarLabel,
                "ProgramArguments": [execPath],
                "LimitLoadToSessionType": "Aqua",
                "RunAtLoad": true,
                "KeepAlive": false,
            ]
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
                try ShellHelper.atomicWriteSecureFile(path: profile.menubarPlistPath, data: data, mode: 0o644)
                footerStatusLabel.stringValue = L("已开启菜单栏开机自启", "Menu bar autostart enabled")
            } catch {
                footerStatusLabel.stringValue = L("写入自启 plist 失败: ", "Failed to write autostart plist: ") + error.localizedDescription
                menubarAutostartCheck.state = .off
            }
        } else {
            _ = ShellHelper.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(profile.menubarLabel)"], timeout: 3.0)
            try? FileManager.default.removeItem(atPath: profile.menubarPlistPath)
            footerStatusLabel.stringValue = L("已关闭菜单栏开机自启", "Menu bar autostart disabled")
        }
    }

    @objc private func testPrimaryClicked() {
        let host = primaryHostField.stringValue
        let port = Int(primaryPortField.stringValue) ?? 1883
        let user = primaryUserField.stringValue
        let pass = primaryPassField.stringValue
        let tls = (primaryTlsCheck.state == .on)
        primaryTestBtn.isEnabled = false
        primaryTestLabel.textColor = .secondaryLabelColor
        primaryTestLabel.stringValue = L("正在连接测试…", "Testing…")
        let tester = MQTTTester()
        activeTester = tester
        tester.test(host: host, port: port, username: user, password: pass, useTLS: tls) { [weak self] ok, msg in
            guard let self = self else { return }
            self.primaryTestBtn.isEnabled = true
            self.primaryTestLabel.textColor = ok ? .systemGreen : .systemRed
            self.primaryTestLabel.stringValue = msg
        }
    }

    @objc private func testFallbackClicked() {
        let host = fallbackHostField.stringValue
        let port = Int(fallbackPortField.stringValue) ?? 8883
        let user = fallbackUserField.stringValue
        let pass = fallbackPassField.stringValue
        let tls = (fallbackTlsCheck.state == .on)
        fallbackTestBtn.isEnabled = false
        fallbackTestLabel.textColor = .secondaryLabelColor
        fallbackTestLabel.stringValue = L("正在连接测试…", "Testing…")
        let tester = MQTTTester()
        activeTester = tester
        tester.test(host: host, port: port, username: user, password: pass, useTLS: tls) { [weak self] ok, msg in
            guard let self = self else { return }
            self.fallbackTestBtn.isEnabled = true
            self.fallbackTestLabel.textColor = ok ? .systemGreen : .systemRed
            self.fallbackTestLabel.stringValue = msg
        }
    }

    private func saveConfigToDisk() -> Bool {
        let pHost = primaryHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pHost.isEmpty else {
            footerStatusLabel.stringValue = L("错误：主链路 MQTT 主机不能为空", "Error: Primary MQTT host is required")
            return false
        }
        guard let pPort = Int(primaryPortField.stringValue), pPort > 0, pPort <= 65535 else {
            footerStatusLabel.stringValue = L("错误：主链路端口无效", "Error: Invalid primary port")
            return false
        }
        let ac = max(2, Int(acIntervalField.stringValue) ?? 5)
        let bat = max(2, Int(batteryIntervalField.stringValue) ?? 25)
        let probe = max(15, Int(lanProbeField.stringValue) ?? 60)
        acIntervalField.stringValue = String(ac)
        batteryIntervalField.stringValue = String(bat)
        lanProbeField.stringValue = String(probe)

        var cfg = currentConfig
        let devName = deviceNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let devId = deviceIdField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseTopic = baseTopicField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = discoveryPrefixField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        if !devName.isEmpty || cfg["device_name"] != nil { cfg["device_name"] = devName }
        if !devId.isEmpty || cfg["device_id"] != nil { cfg["device_id"] = devId }
        if !baseTopic.isEmpty || cfg["base_topic"] != nil { cfg["base_topic"] = baseTopic }
        cfg["discovery_prefix"] = prefix.isEmpty ? "homeassistant" : prefix

        if languagePopup.indexOfSelectedItem == 1 { cfg["language"] = "zh" }
        else if languagePopup.indexOfSelectedItem == 2 { cfg["language"] = "en" }

        cfg["ac_interval"] = ac
        cfg["battery_interval"] = bat
        cfg["lan_probe_interval"] = probe

        var prim = cfg["primary"] as? [String: Any] ?? [:]
        prim["name"] = primaryNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "LAN" : primaryNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        prim["host"] = pHost
        prim["port"] = pPort
        prim["username"] = primaryUserField.stringValue
        prim["password"] = primaryPassField.stringValue
        prim["tls"] = (primaryTlsCheck.state == .on)
        cfg["primary"] = prim

        if fallbackEnableCheck.state == .on {
            let fHost = fallbackHostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fHost.isEmpty, let fPort = Int(fallbackPortField.stringValue), fPort > 0, fPort <= 65535 else {
                footerStatusLabel.stringValue = L("错误：备用链路主机或端口无效", "Error: Invalid fallback host or port")
                return false
            }
            var fb = (cfg["fallback"] as? [String: Any]) ?? [:]
            fb["name"] = fallbackNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Cloud" : fallbackNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            fb["host"] = fHost
            fb["port"] = fPort
            fb["username"] = fallbackUserField.stringValue
            fb["password"] = fallbackPassField.stringValue
            fb["tls"] = (fallbackTlsCheck.state == .on)
            cfg["fallback"] = fb
        } else {
            cfg["fallback"] = NSNull()
        }

        if controlsDirty || cfg["controls"] != nil {
            var ctrl = cfg["controls"] as? [String: Any] ?? [:]
            for (k, cb) in controlChecks {
                ctrl[k] = (cb.state == .on)
            }
            cfg["controls"] = ctrl
        }

        do {
            let jsonData = try JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted, .sortedKeys])
            var finalData = jsonData
            finalData.append(0x0A)
            try ShellHelper.atomicWriteSecureFile(path: profile.configPath, data: finalData, mode: 0o600)
            currentConfig = cfg
            controlsDirty = false
            return true
        } catch {
            footerStatusLabel.stringValue = L("保存失败: ", "Save failed: ") + error.localizedDescription
            return false
        }
    }

    @objc private func saveOnlyClicked() {
        if saveConfigToDisk() {
            footerStatusLabel.stringValue = L("配置已保存 (0600)，重启服务后生效", "Config saved (0600); restart daemon to apply")
        }
    }

    @objc private func saveAndRestartClicked() {
        guard saveConfigToDisk() else { return }
        restartServiceClicked()
    }
}

// MARK: - AppDelegate (Menu Bar Status Item)

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let profile = AppProfile.load()
    private var statusItem: NSStatusItem! // strong reference prevents deallocation
    private let menu = NSMenu()
    private var settingsWC: SettingsWindowController?

    private let headerItem = NSMenuItem(title: L("正在检查状态…", "Checking status…"), action: nil, keyEquivalent: "")
    private let telemetryItem1 = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let telemetryItem2 = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let toggleRunItem = NSMenuItem(title: L("重启后台服务", "Restart Daemon"), action: #selector(restartDaemon), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: notify existing instance to show settings and exit
        if let bid = Bundle.main.bundleIdentifier {
            let myPid = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid).filter { $0.processIdentifier != myPid }
            if !others.isEmpty {
                DistributedNotificationCenter.default().postNotificationName(showSettingsNotification, object: nil, userInfo: nil, deliverImmediately: true)
                NSApp.terminate(nil)
                return
            }
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleShowSettingsNotification),
            name: showSettingsNotification,
            object: nil
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = Bundle.main.image(forResource: NSImage.Name("trayTemplate")) {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "HA"
        }
        statusItem.button?.toolTip = L("Apple Silicon HA 遥测", "Apple Silicon HA Telemetry")

        headerItem.isEnabled = false
        telemetryItem1.isEnabled = false
        telemetryItem2.isEnabled = false
        telemetryItem1.isHidden = true
        telemetryItem2.isHidden = true

        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(headerItem)
        menu.addItem(telemetryItem1)
        menu.addItem(telemetryItem2)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: L("打开设置面板…", "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        openItem.target = self
        menu.addItem(openItem)

        toggleRunItem.target = self
        menu.addItem(toggleRunItem)

        let startStopItem = NSMenuItem(title: L("启动 / 停止服务", "Start / Stop Service"), action: #selector(toggleDaemonStartStop), keyEquivalent: "")
        startStopItem.target = self
        menu.addItem(startStopItem)

        menu.addItem(.separator())

        let logsItem = NSMenuItem(title: L("查看运行日志…", "View Logs…"), action: #selector(openLogs), keyEquivalent: "")
        logsItem.target = self
        menu.addItem(logsItem)

        let revealItem = NSMenuItem(title: L("在访达中打开配置", "Reveal Config in Finder"), action: #selector(revealConfig), keyEquivalent: "")
        revealItem.target = self
        menu.addItem(revealItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("退出菜单栏（保持后台运行）", "Quit Menu Bar (Keep Daemon)"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    @objc private func handleShowSettingsNotification() {
        DispatchQueue.main.async { [weak self] in
            self?.openSettings()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        let snap = ShellHelper.fetchSnapshot(profile: profile)
        if snap.launchdRunning {
            let link = snap.activeLink.isEmpty ? "" : " · \(snap.activeLink)"
            let iv = snap.pollInterval > 0 ? " · \(snap.pollInterval)s" : ""
            headerItem.title = snap.socketReachable
                ? (snap.connected ? L("后台运行中\(link)\(iv)", "Running\(link)\(iv)") : L("后台运行中 · 连接中", "Running · Connecting"))
                : L("后台运行中 (PID \(snap.pid))", "Running (PID \(snap.pid))")
            toggleRunItem.title = L("重启后台服务", "Restart Daemon")
            toggleRunItem.isEnabled = true
        } else {
            headerItem.title = L("后台服务未运行", "Daemon Stopped")
            toggleRunItem.title = L("启动后台服务", "Start Daemon")
            toggleRunItem.isEnabled = true
        }

        let t = snap.telemetry
        if snap.socketReachable && !t.isEmpty {
            let cpu = (t["cpu_load"] as? NSNumber).map { String(format: "%.0f%%", $0.doubleValue) } ?? "--"
            let gpu = (t["gpu_load"] as? NSNumber).map { String(format: "%.0f%%", $0.doubleValue) } ?? "--"
            let temp = (t["cpu_temp"] as? NSNumber).map { String(format: "%.1f°C", $0.doubleValue) } ?? "--"
            let pwr = (t["system_power"] as? NSNumber).map { String(format: "%.1fW", $0.doubleValue) } ?? "--"
            telemetryItem1.title = "CPU \(cpu) · GPU \(gpu) · \(temp) · \(pwr)"
            telemetryItem1.isHidden = false

            var line2: [String] = []
            if let bat = t["battery_level"] as? NSNumber {
                let ps = (t["external_connected"] as? Bool ?? snap.onAC) ? L("插电", "AC") : L("电池", "Bat")
                line2.append("\(L("电池", "Bat")) \(bat.intValue)% (\(ps))")
            }
            if let fan = t["fan_rpm"] as? NSNumber {
                line2.append("\(L("风扇", "Fan")) \(fan.intValue) RPM")
            }
            if let mem = t["memory_usage"] as? NSNumber {
                line2.append("\(L("内存", "RAM")) \(Int(round(mem.doubleValue)))%")
            }
            if line2.isEmpty {
                telemetryItem2.isHidden = true
            } else {
                telemetryItem2.title = line2.joined(separator: " · ")
                telemetryItem2.isHidden = false
            }
        } else {
            telemetryItem1.isHidden = true
            telemetryItem2.isHidden = true
        }
    }

    private func ensureSettingsController() -> SettingsWindowController {
        if let wc = settingsWC { return wc }
        let wc = SettingsWindowController(profile: profile)
        settingsWC = wc
        return wc
    }

    @objc private func openSettings() {
        ensureSettingsController().showAndStartTimer(selectTab: nil)
    }

    @objc private func openLogs() {
        ensureSettingsController().showAndStartTimer(selectTab: 3)
    }

    @objc private func revealConfig() {
        let dir = (profile.configPath as NSString).deletingLastPathComponent
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    @objc private func restartDaemon() {
        let uid = ShellHelper.uid()
        let target = "gui/\(uid)/\(profile.serviceLabel)"
        let plist = profile.plistPath
        DispatchQueue.global(qos: .userInitiated).async {
            let (rc, _, _) = ShellHelper.run("/bin/launchctl", ["print", target], timeout: 3.0)
            if rc == 0 {
                _ = ShellHelper.run("/bin/launchctl", ["kickstart", "-k", target], timeout: 10.0)
            } else {
                _ = ShellHelper.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist], timeout: 10.0)
            }
        }
    }

    @objc private func toggleDaemonStartStop() {
        let uid = ShellHelper.uid()
        let target = "gui/\(uid)/\(profile.serviceLabel)"
        let plist = profile.plistPath
        DispatchQueue.global(qos: .userInitiated).async {
            let (rc, _, _) = ShellHelper.run("/bin/launchctl", ["print", target], timeout: 3.0)
            if rc == 0 {
                _ = ShellHelper.run("/bin/launchctl", ["bootout", target], timeout: 10.0)
            } else {
                _ = ShellHelper.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist], timeout: 10.0)
            }
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
