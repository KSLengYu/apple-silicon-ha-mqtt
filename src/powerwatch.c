#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static io_connect_t g_root_port = 0;
static IONotificationPortRef g_notify_port = NULL;
static io_object_t g_notifier = 0;
static int g_last_ac = -1;

static int query_is_ac(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return 1;
    CFStringRef src = IOPSGetProvidingPowerSourceType(info);
    int is_ac = 1;
    if (src) {
        is_ac = CFEqual(src, CFSTR("AC Power")) ? 1 : 0;
    }
    CFRelease(info);
    return is_ac;
}

static void power_source_cb(void *ctx) {
    (void)ctx;
    int is_ac = query_is_ac();
    if (is_ac != g_last_ac) {
        g_last_ac = is_ac;
        printf("%s\n", is_ac ? "POWER_AC" : "POWER_BATTERY");
        fflush(stdout);
    }
}

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void wait_for_sleep_ack(int timeout_ms) {
    int64_t deadline = mono_ms() + timeout_ms;
    char line[32];
    size_t pos = 0;
    for (;;) {
        int64_t rem = deadline - mono_ms();
        if (rem <= 0) return;
        struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
        int pr = poll(&pfd, 1, (int)rem);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (pr == 0) return;
        if (pfd.revents & POLLIN) {
            char ch = 0;
            ssize_t r = read(STDIN_FILENO, &ch, 1);
            if (r == 0) return;
            if (r < 0) {
                if (errno == EINTR) continue;
                return;
            }
            if (ch == '\n') {
                line[pos] = '\0';
                if (strcmp(line, "ACK_SLEEP") == 0) return;
                pos = 0;
            } else if (pos + 1 < sizeof(line)) {
                line[pos++] = ch;
            }
        } else if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
            return;
        }
    }
}

static void sleep_cb(void *refcon, io_service_t service, natural_t msg_type, void *msg_arg) {
    (void)refcon;
    (void)service;
    switch (msg_type) {
        case kIOMessageCanSystemSleep:
            IOAllowPowerChange(g_root_port, (long)msg_arg);
            break;
        case kIOMessageSystemWillSleep:
            printf("WILL_SLEEP\n");
            fflush(stdout);
            wait_for_sleep_ack(2500);
            IOAllowPowerChange(g_root_port, (long)msg_arg);
            break;
        case kIOMessageSystemHasPoweredOn:
            printf("DID_WAKE\n");
            fflush(stdout);
            power_source_cb(NULL);
            break;
        default:
            break;
    }
}

int main(void) {
    g_root_port = IORegisterForSystemPower(NULL, &g_notify_port, sleep_cb, &g_notifier);
    if (g_root_port == 0) {
        fprintf(stderr, "IORegisterForSystemPower failed\n");
        return 1;
    }

    CFRunLoopAddSource(
        CFRunLoopGetCurrent(),
        IONotificationPortGetRunLoopSource(g_notify_port),
        kCFRunLoopCommonModes
    );

    CFRunLoopSourceRef ps_src = IOPSNotificationCreateRunLoopSource(power_source_cb, NULL);
    if (ps_src) {
        CFRunLoopAddSource(CFRunLoopGetCurrent(), ps_src, kCFRunLoopCommonModes);
        CFRelease(ps_src);
    }

    g_last_ac = query_is_ac();
    printf("READY\n");
    printf("%s\n", g_last_ac ? "POWER_AC" : "POWER_BATTERY");
    fflush(stdout);

    CFRunLoopRun();
    return 0;
}
