#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOKitLib.h>
#include <ctype.h>
#include <dlfcn.h>
#include <mach/host_info.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <math.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statvfs.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

/* ---------------- AppleSMC structs ---------------- */
typedef struct {
    uint8_t major;
    uint8_t minor;
    uint8_t build;
    uint8_t reserved;
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
    uint32_t key;
    SMCKeyData_vers_t vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t keyInfo;
    uint8_t result;
    uint8_t status;
    uint8_t data8;
    uint32_t data32;
    uint8_t bytes[32];
} SMCKeyData_t;

_Static_assert(sizeof(SMCKeyData_t) == 80, "SMCKeyData_t must be 80 bytes");

#define KERNEL_INDEX_SMC 2
#define SMC_CMD_READ_BYTES 5
#define SMC_CMD_READ_KEYINFO 9

#define kIOHIDEventTypeTemperature 15
#define kIOHIDEventFieldTemperatureLevel (kIOHIDEventTypeTemperature << 16)

/* ---------------- Dynamic symbol typedefs ---------------- */
typedef CFDictionaryRef (*ior_copy_ch_fn)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
typedef void *(*ior_create_sub_fn)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
typedef CFDictionaryRef (*ior_create_samples_fn)(void *, CFMutableDictionaryRef, CFTypeRef);
typedef CFDictionaryRef (*ior_create_delta_fn)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
typedef CFStringRef (*ior_get_str_fn)(CFDictionaryRef);
typedef int64_t (*ior_get_int_fn)(CFDictionaryRef, int32_t);

typedef int (*ds_get_br_fn)(CGDirectDisplayID, float *);
typedef int (*ds_set_br_fn)(CGDirectDisplayID, float);
typedef void (*sac_lock_fn)(void);

typedef CFTypeRef (*hid_create_client_fn)(CFAllocatorRef);
typedef void (*hid_set_matching_fn)(CFTypeRef, CFDictionaryRef);
typedef CFArrayRef (*hid_copy_services_fn)(CFTypeRef);
typedef CFTypeRef (*hid_copy_prop_fn)(CFTypeRef, CFStringRef);
typedef CFTypeRef (*hid_copy_event_fn)(CFTypeRef, int64_t, int32_t, int64_t);
typedef double (*hid_get_float_fn)(CFTypeRef, int32_t);

/* ---------------- Global state ---------------- */
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_initialized = 0;

static io_connect_t g_smc_conn = 0;
static mach_port_t g_host_port = MACH_PORT_NULL;
static uint64_t g_memsize = 0;
static vm_size_t g_page_size = 4096;
static time_t g_boot_sec = 0;
static char g_hw_model[128] = "Mac";
static char g_cpu_brand[128] = "Apple Silicon";
static int g_fan_count = 0;
static int g_fan1_max = 0;
static int g_fan2_max = 0;

static int g_prev_cpu_valid = 0;
static uint32_t g_prev_cpu[4] = {0, 0, 0, 0};

static void *g_ior_lib = NULL;
static ior_copy_ch_fn fn_ior_copy_ch = NULL;
static ior_create_sub_fn fn_ior_create_sub = NULL;
static ior_create_samples_fn fn_ior_create_samples = NULL;
static ior_create_delta_fn fn_ior_create_delta = NULL;
static ior_get_str_fn fn_ior_ch_name = NULL;
static ior_get_str_fn fn_ior_ch_unit = NULL;
static ior_get_int_fn fn_ior_simple_int = NULL;

static void *g_ior_sub = NULL;
static CFMutableDictionaryRef g_ior_sub_ch = NULL;
static CFDictionaryRef g_ior_prev = NULL;
static double g_ior_prev_ts = 0.0;

static void *g_ds_lib = NULL;
static ds_get_br_fn fn_ds_get_br = NULL;
static ds_set_br_fn fn_ds_set_br = NULL;

static void *g_login_lib = NULL;
static sac_lock_fn fn_sac_lock = NULL;

static hid_create_client_fn fn_hid_create = NULL;
static hid_set_matching_fn fn_hid_set_match = NULL;
static hid_copy_services_fn fn_hid_copy_svcs = NULL;
static hid_copy_prop_fn fn_hid_copy_prop = NULL;
static hid_copy_event_fn fn_hid_copy_event = NULL;
static hid_get_float_fn fn_hid_get_float = NULL;

static double mono_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static uint32_t fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8) |
           ((uint32_t)(uint8_t)s[3]);
}

static int ends_with(const char *s, const char *suffix) {
    size_t sl = strlen(s), sufl = strlen(suffix);
    if (sufl > sl) return 0;
    return strcmp(s + sl - sufl, suffix) == 0;
}

static int is_indexed_prefix(const char *s, const char *prefix) {
    size_t pl = strlen(prefix);
    if (strncmp(s, prefix, pl) != 0) return 0;
    if (!isdigit((unsigned char)s[pl])) return 0;
    const char *p = s + pl;
    while (*p) {
        if (!isdigit((unsigned char)*p)) return 0;
        p++;
    }
    return 1;
}

static void json_escape(const char *in, char *out, size_t out_len) {
    size_t j = 0;
    for (size_t i = 0; in[i] != '\0' && j + 2 < out_len; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') {
            if (j + 3 >= out_len) break;
            out[j++] = '\\';
            out[j++] = (char)c;
        } else if (c >= 0x20) {
            out[j++] = (char)c;
        }
    }
    out[j] = '\0';
}

/* ---------------- SMC helpers ---------------- */
static int smc_read_double(const char *key, double *out_val) {
    if (!g_smc_conn || !key || strlen(key) != 4) return -1;
    SMCKeyData_t in, out;
    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = fourcc(key);
    in.data8 = SMC_CMD_READ_KEYINFO;
    size_t out_sz = sizeof(out);
    if (IOConnectCallStructMethod(g_smc_conn, KERNEL_INDEX_SMC, &in, sizeof(in), &out, &out_sz) != KERN_SUCCESS ||
        out.result != 0) {
        return -1;
    }
    uint32_t dsize = out.keyInfo.dataSize;
    uint32_t dtype = out.keyInfo.dataType;
    if (dsize == 0 || dsize > 32) return -1;

    memset(&in, 0, sizeof(in));
    memset(&out, 0, sizeof(out));
    in.key = fourcc(key);
    in.keyInfo.dataSize = dsize;
    in.data8 = SMC_CMD_READ_BYTES;
    out_sz = sizeof(out);
    if (IOConnectCallStructMethod(g_smc_conn, KERNEL_INDEX_SMC, &in, sizeof(in), &out, &out_sz) != KERN_SUCCESS ||
        out.result != 0) {
        return -1;
    }

    if (dtype == fourcc("flt ") && dsize == 4) {
        float f = 0.0f;
        memcpy(&f, out.bytes, 4);
        if (isnan(f) || isinf(f)) return -1;
        *out_val = (double)f;
        return 0;
    }
    if (dtype == fourcc("sp78") && dsize == 2) {
        int16_t raw = (int16_t)(((uint16_t)out.bytes[0] << 8) | out.bytes[1]);
        *out_val = (double)raw / 256.0;
        return 0;
    }
    if (dtype == fourcc("fpe2") && dsize == 2) {
        uint16_t raw = (uint16_t)(((uint16_t)out.bytes[0] << 8) | out.bytes[1]);
        *out_val = (double)raw / 4.0;
        return 0;
    }
    if (dtype == fourcc("ui8 ") && dsize == 1) {
        *out_val = (double)out.bytes[0];
        return 0;
    }
    if (dtype == fourcc("ui16") && dsize == 2) {
        uint16_t raw = (uint16_t)(((uint16_t)out.bytes[0] << 8) | out.bytes[1]);
        *out_val = (double)raw;
        return 0;
    }
    return -1;
}

/* ---------------- IOHID thermal fallback ---------------- */
static void read_hid_thermals(double *cpu_avg, double *cpu_max, int *cpu_ok, double *gpu_avg, int *gpu_ok) {
    if (!fn_hid_create || !fn_hid_set_match || !fn_hid_copy_svcs ||
        !fn_hid_copy_prop || !fn_hid_copy_event || !fn_hid_get_float) {
        return;
    }
    CFTypeRef client = fn_hid_create(kCFAllocatorDefault);
    if (!client) return;

    int page_val = 0xFF00;
    int usage_val = 5;
    CFNumberRef page_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page_val);
    CFNumberRef usage_num = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage_val);
    const void *keys[2] = {CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage")};
    const void *vals[2] = {page_num, usage_num};
    CFDictionaryRef matching = CFDictionaryCreate(
        kCFAllocatorDefault, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFRelease(page_num);
    CFRelease(usage_num);

    fn_hid_set_match(client, matching);
    CFRelease(matching);

    CFArrayRef svcs = fn_hid_copy_svcs(client);
    if (!svcs) {
        CFRelease(client);
        return;
    }

    double c_sum = 0.0, c_max = 0.0, g_sum = 0.0;
    int c_cnt = 0, g_cnt = 0;
    CFIndex n = CFArrayGetCount(svcs);
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef svc = CFArrayGetValueAtIndex(svcs, i);
        CFTypeRef prod = fn_hid_copy_prop(svc, CFSTR("Product"));
        if (!prod) continue;
        if (CFGetTypeID(prod) != CFStringGetTypeID()) {
            CFRelease(prod);
            continue;
        }
        char name[128] = {0};
        CFStringGetCString((CFStringRef)prod, name, sizeof(name), kCFStringEncodingUTF8);
        CFRelease(prod);

        int is_cpu = (strstr(name, "tdie") != NULL ||
                      strstr(name, "eACC MTR Temp") != NULL ||
                      strstr(name, "pACC MTR Temp") != NULL ||
                      strstr(name, "SOC MTR Temp") != NULL);
        int is_gpu = (strstr(name, "GPU MTR Temp") != NULL);
        if (!is_cpu && !is_gpu) continue;

        CFTypeRef ev = fn_hid_copy_event(svc, kIOHIDEventTypeTemperature, 0, 0);
        if (!ev) continue;
        double temp = fn_hid_get_float(ev, kIOHIDEventFieldTemperatureLevel);
        CFRelease(ev);
        if (!isfinite(temp) || temp <= 5.0 || temp >= 125.0) continue;

        if (is_cpu) {
            c_sum += temp;
            if (c_cnt == 0 || temp > c_max) c_max = temp;
            c_cnt++;
        } else if (is_gpu) {
            g_sum += temp;
            g_cnt++;
        }
    }

    if (!*cpu_ok && c_cnt > 0) {
        *cpu_avg = c_sum / c_cnt;
        *cpu_max = c_max;
        *cpu_ok = 1;
    }
    if (!*gpu_ok && g_cnt > 0) {
        *gpu_avg = g_sum / g_cnt;
        *gpu_ok = 1;
    }

    CFRelease(svcs);
    CFRelease(client);
}

/* ---------------- CF helpers ---------------- */
static int cf_get_i64(CFDictionaryRef dict, CFStringRef key, int64_t *out) {
    if (!dict) return -1;
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val) return -1;
    CFTypeID tid = CFGetTypeID(val);
    if (tid == CFNumberGetTypeID()) {
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, out)) return 0;
    } else if (tid == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)val) ? 1 : 0;
        return 0;
    }
    return -1;
}

static int cf_get_bool(CFDictionaryRef dict, CFStringRef key, int *out) {
    if (!dict) return -1;
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val) return -1;
    CFTypeID tid = CFGetTypeID(val);
    if (tid == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)val) ? 1 : 0;
        return 0;
    } else if (tid == CFNumberGetTypeID()) {
        int64_t v = 0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &v)) {
            *out = (v != 0) ? 1 : 0;
            return 0;
        }
    }
    return -1;
}

static double unit_scale(const char *unit) {
    if (!unit) return 0.0;
    if (strcmp(unit, "nJ") == 0) return 1e-9;
    if (strcmp(unit, "uJ") == 0) return 1e-6;
    if (strcmp(unit, "mJ") == 0) return 1e-3;
    if (strcmp(unit, "J") == 0) return 1.0;
    return 0.0;
}

/* ---------------- Hardware helpers ---------------- */
static int find_builtin_display(CGDirectDisplayID *out_id) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(16, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            if (CGDisplayIsBuiltin(displays[i])) {
                *out_id = displays[i];
                return 1;
            }
        }
    }
    return 0;
}

static int ca_get_default_output(AudioDeviceID *out_dev) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 sz = sizeof(AudioDeviceID);
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, out_dev);
    return (st == noErr && *out_dev != kAudioObjectUnknown) ? 0 : -1;
}

static int read_cpu_load(double *out_pct) {
    if (g_host_port == MACH_PORT_NULL) return -1;
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(g_host_port, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS) {
        return -1;
    }
    uint32_t cur[4] = {
        info.cpu_ticks[CPU_STATE_USER],
        info.cpu_ticks[CPU_STATE_SYSTEM],
        info.cpu_ticks[CPU_STATE_IDLE],
        info.cpu_ticks[CPU_STATE_NICE]
    };
    if (!g_prev_cpu_valid) {
        memcpy(g_prev_cpu, cur, sizeof(cur));
        g_prev_cpu_valid = 1;
        usleep(150000);
        count = HOST_CPU_LOAD_INFO_COUNT;
        if (host_statistics(g_host_port, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS) {
            return -1;
        }
        cur[0] = info.cpu_ticks[CPU_STATE_USER];
        cur[1] = info.cpu_ticks[CPU_STATE_SYSTEM];
        cur[2] = info.cpu_ticks[CPU_STATE_IDLE];
        cur[3] = info.cpu_ticks[CPU_STATE_NICE];
    }
    uint32_t du = cur[0] - g_prev_cpu[0];
    uint32_t ds = cur[1] - g_prev_cpu[1];
    uint32_t di = cur[2] - g_prev_cpu[2];
    uint32_t dn = cur[3] - g_prev_cpu[3];
    memcpy(g_prev_cpu, cur, sizeof(cur));
    uint64_t total = (uint64_t)du + ds + di + dn;
    if (total == 0) return -1;
    *out_pct = ((double)(du + ds + dn) * 100.0) / (double)total;
    return 0;
}

static int read_low_power_mode(void) {
    Class cls = objc_getClass("NSProcessInfo");
    if (!cls) return 0;
    id (*msg_id)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    BOOL (*msg_bool)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
    id pi = msg_id((id)cls, sel_registerName("processInfo"));
    if (!pi) return 0;
    return msg_bool(pi, sel_registerName("isLowPowerModeEnabled")) ? 1 : 0;
}

/* ---------------- Public API ---------------- */
int mac_init(void) {
    pthread_mutex_lock(&g_lock);
    if (g_initialized) {
        pthread_mutex_unlock(&g_lock);
        return 0;
    }

    size_t sz = sizeof(g_memsize);
    sysctlbyname("hw.memsize", &g_memsize, &sz, NULL, 0);

    sz = sizeof(g_hw_model) - 1;
    if (sysctlbyname("hw.model", g_hw_model, &sz, NULL, 0) != 0) {
        strncpy(g_hw_model, "Mac", sizeof(g_hw_model) - 1);
    }

    sz = sizeof(g_cpu_brand) - 1;
    if (sysctlbyname("machdep.cpu.brand_string", g_cpu_brand, &sz, NULL, 0) != 0) {
        strncpy(g_cpu_brand, "Apple Silicon", sizeof(g_cpu_brand) - 1);
    }

    struct timeval bt;
    sz = sizeof(bt);
    if (sysctlbyname("kern.boottime", &bt, &sz, NULL, 0) == 0) {
        g_boot_sec = bt.tv_sec;
    }
    if (g_host_port == MACH_PORT_NULL) {
        g_host_port = mach_host_self();
    }
    host_page_size(g_host_port, &g_page_size);

    io_service_t smc_svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (smc_svc) {
        if (IOServiceOpen(smc_svc, mach_task_self(), 0, &g_smc_conn) != KERN_SUCCESS) {
            g_smc_conn = 0;
        }
        IOObjectRelease(smc_svc);
    }

    double fnum = 0.0, fmax = 0.0;
    if (smc_read_double("FNum", &fnum) == 0 && fnum >= 0.0) {
        g_fan_count = (int)llround(fnum);
    }
    if (g_fan_count >= 1 && smc_read_double("F0Mx", &fmax) == 0) g_fan1_max = (int)llround(fmax);
    if (g_fan_count >= 2 && smc_read_double("F1Mx", &fmax) == 0) g_fan2_max = (int)llround(fmax);

    /* dlopen private frameworks */
    g_ior_lib = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY);
    if (g_ior_lib) {
        fn_ior_copy_ch = (ior_copy_ch_fn)dlsym(g_ior_lib, "IOReportCopyChannelsInGroup");
        fn_ior_create_sub = (ior_create_sub_fn)dlsym(g_ior_lib, "IOReportCreateSubscription");
        fn_ior_create_samples = (ior_create_samples_fn)dlsym(g_ior_lib, "IOReportCreateSamples");
        fn_ior_create_delta = (ior_create_delta_fn)dlsym(g_ior_lib, "IOReportCreateSamplesDelta");
        fn_ior_ch_name = (ior_get_str_fn)dlsym(g_ior_lib, "IOReportChannelGetChannelName");
        fn_ior_ch_unit = (ior_get_str_fn)dlsym(g_ior_lib, "IOReportChannelGetUnitLabel");
        fn_ior_simple_int = (ior_get_int_fn)dlsym(g_ior_lib, "IOReportSimpleGetIntegerValue");

        if (fn_ior_copy_ch && fn_ior_create_sub && fn_ior_create_samples &&
            fn_ior_create_delta && fn_ior_ch_name && fn_ior_ch_unit && fn_ior_simple_int) {
            CFDictionaryRef ch = fn_ior_copy_ch(CFSTR("Energy Model"), NULL, 0, 0, 0);
            if (ch) {
                CFMutableDictionaryRef mch = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, ch);
                CFRelease(ch);
                if (mch) {
                    CFMutableDictionaryRef sub_ch = NULL;
                    g_ior_sub = fn_ior_create_sub(NULL, mch, &sub_ch, 0, NULL);
                    CFRelease(mch);
                    if (g_ior_sub && sub_ch) {
                        g_ior_sub_ch = sub_ch;
                        g_ior_prev = fn_ior_create_samples(g_ior_sub, g_ior_sub_ch, NULL);
                        g_ior_prev_ts = mono_sec();
                    } else if (sub_ch) {
                        CFRelease(sub_ch);
                    }
                }
            }
        }
    }

    g_ds_lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    if (g_ds_lib) {
        fn_ds_get_br = (ds_get_br_fn)dlsym(g_ds_lib, "DisplayServicesGetBrightness");
        fn_ds_set_br = (ds_set_br_fn)dlsym(g_ds_lib, "DisplayServicesSetBrightness");
    }

    g_login_lib = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY);
    if (g_login_lib) {
        fn_sac_lock = (sac_lock_fn)dlsym(g_login_lib, "SACLockScreenImmediate");
    }

    /* IOHID thermal fallback symbols from already-linked IOKit */
    fn_hid_create = (hid_create_client_fn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    fn_hid_set_match = (hid_set_matching_fn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
    fn_hid_copy_svcs = (hid_copy_services_fn)dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    fn_hid_copy_prop = (hid_copy_prop_fn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty");
    fn_hid_copy_event = (hid_copy_event_fn)dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
    fn_hid_get_float = (hid_get_float_fn)dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");

    /* Prime CPU baseline */
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (g_host_port != MACH_PORT_NULL &&
        host_statistics(g_host_port, HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) == KERN_SUCCESS) {
        g_prev_cpu[0] = info.cpu_ticks[CPU_STATE_USER];
        g_prev_cpu[1] = info.cpu_ticks[CPU_STATE_SYSTEM];
        g_prev_cpu[2] = info.cpu_ticks[CPU_STATE_IDLE];
        g_prev_cpu[3] = info.cpu_ticks[CPU_STATE_NICE];
        g_prev_cpu_valid = 1;
    }

    g_initialized = 1;
    pthread_mutex_unlock(&g_lock);
    return 0;
}

void mac_cleanup(void) {
    pthread_mutex_lock(&g_lock);
    if (g_ior_prev) { CFRelease(g_ior_prev); g_ior_prev = NULL; }
    if (g_ior_sub_ch) { CFRelease(g_ior_sub_ch); g_ior_sub_ch = NULL; }
    if (g_ior_sub) { CFRelease(g_ior_sub); g_ior_sub = NULL; }
    if (g_smc_conn) { IOServiceClose(g_smc_conn); g_smc_conn = 0; }
    if (g_host_port != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), g_host_port);
        g_host_port = MACH_PORT_NULL;
    }
    g_prev_cpu_valid = 0;
    g_initialized = 0;
    pthread_mutex_unlock(&g_lock);
}

void mac_reset_baselines(void) {
    pthread_mutex_lock(&g_lock);
    g_prev_cpu_valid = 0;
    if (g_ior_sub && g_ior_sub_ch && fn_ior_create_samples) {
        CFDictionaryRef fresh = fn_ior_create_samples(g_ior_sub, g_ior_sub_ch, NULL);
        if (fresh) {
            if (g_ior_prev) CFRelease(g_ior_prev);
            g_ior_prev = fresh;
            g_ior_prev_ts = mono_sec();
        }
    }
    pthread_mutex_unlock(&g_lock);
}

int mac_set_brightness(int pct) {
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    pthread_mutex_lock(&g_lock);
    CGDirectDisplayID did = 0;
    if (!fn_ds_set_br || !find_builtin_display(&did)) {
        pthread_mutex_unlock(&g_lock);
        return -1;
    }
    float val = (float)pct / 100.0f;
    int rc = fn_ds_set_br(did, val);
    pthread_mutex_unlock(&g_lock);
    return rc;
}

int mac_set_volume(int pct) {
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    AudioDeviceID dev = kAudioObjectUnknown;
    if (ca_get_default_output(&dev) != 0) return -1;
    Float32 vol = (Float32)pct / 100.0f;

    AudioObjectPropertyAddress addr_vmvc = {
        fourcc("vmvc"),
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectSetPropertyData(dev, &addr_vmvc, 0, NULL, sizeof(vol), &vol) == noErr) {
        return 0;
    }
    int ok = -1;
    for (UInt32 ch = 1; ch <= 2; ch++) {
        AudioObjectPropertyAddress addr_ch = {
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyScopeOutput,
            ch
        };
        if (AudioObjectSetPropertyData(dev, &addr_ch, 0, NULL, sizeof(vol), &vol) == noErr) {
            ok = 0;
        }
    }
    return ok;
}

int mac_set_mute(int muted) {
    AudioDeviceID dev = kAudioObjectUnknown;
    if (ca_get_default_output(&dev) != 0) return -1;
    UInt32 val = muted ? 1 : 0;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput,
        kAudioObjectPropertyElementMain
    };
    return (AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(val), &val) == noErr) ? 0 : -1;
}

int mac_lock_screen(void) {
    pthread_mutex_lock(&g_lock);
    sac_lock_fn fn = fn_sac_lock;
    pthread_mutex_unlock(&g_lock);
    if (!fn) return -1;
    fn();
    return 0;
}

int mac_sample_json(char *buf, size_t buf_len) {
    if (!buf || buf_len < 1536) return -1;
    pthread_mutex_lock(&g_lock);
    if (!g_initialized) {
        pthread_mutex_unlock(&g_lock);
        return -2;
    }

    /* 1. CPU Load */
    double cpu_load = 0.0;
    int cpu_ok = (read_cpu_load(&cpu_load) == 0);

    /* 2. Memory */
    vm_statistics64_data_t vm;
    mach_msg_type_number_t vm_cnt = HOST_VM_INFO64_COUNT;
    double mem_pct = 0.0, mem_used_gb = 0.0, mem_total_gb = (double)g_memsize / (1024.0 * 1024.0 * 1024.0);
    double mem_active_gb = 0.0, mem_wired_gb = 0.0, mem_comp_gb = 0.0, mem_cached_gb = 0.0;
    int mem_ok = 0;
    if (g_memsize > 0 && g_host_port != MACH_PORT_NULL &&
        host_statistics64(g_host_port, HOST_VM_INFO64, (host_info64_t)&vm, &vm_cnt) == KERN_SUCCESS) {
        double ps = (double)g_page_size;
        double active = (double)vm.active_count * ps;
        double wired = (double)vm.wire_count * ps;
        double comp = (double)vm.compressor_page_count * ps;
        double cached = (double)vm.inactive_count * ps;
        double used = active + wired + comp;
        mem_used_gb = used / (1024.0 * 1024.0 * 1024.0);
        mem_active_gb = active / (1024.0 * 1024.0 * 1024.0);
        mem_wired_gb = wired / (1024.0 * 1024.0 * 1024.0);
        mem_comp_gb = comp / (1024.0 * 1024.0 * 1024.0);
        mem_cached_gb = cached / (1024.0 * 1024.0 * 1024.0);
        mem_pct = used * 100.0 / (double)g_memsize;
        mem_ok = 1;
    }

    /* 3. IOReport Energy Model (Base/Pro/Max/Ultra) */
    int pwr_ok = 0;
    double cpu_w = 0.0, gpu_w = 0.0, ane_w = 0.0, dram_w = 0.0, ecpu_w = 0.0, pcpu_w = 0.0;
    if (g_ior_sub && g_ior_sub_ch && g_ior_prev && fn_ior_create_samples && fn_ior_create_delta) {
        double now = mono_sec();
        double dt = now - g_ior_prev_ts;
        if (dt >= 0.05 && dt <= 3600.0) {
            CFDictionaryRef cur = fn_ior_create_samples(g_ior_sub, g_ior_sub_ch, NULL);
            if (cur) {
                CFDictionaryRef delta = fn_ior_create_delta(g_ior_prev, cur, NULL);
                CFRelease(g_ior_prev);
                g_ior_prev = cur;
                g_ior_prev_ts = now;
                if (delta) {
                    CFArrayRef arr = (CFArrayRef)CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
                    if (arr && CFGetTypeID(arr) == CFArrayGetTypeID()) {
                        CFIndex n = CFArrayGetCount(arr);
                        for (CFIndex i = 0; i < n; i++) {
                            CFDictionaryRef item = (CFDictionaryRef)CFArrayGetValueAtIndex(arr, i);
                            CFStringRef name_ref = fn_ior_ch_name(item);
                            CFStringRef unit_ref = fn_ior_ch_unit(item);
                            if (!name_ref || !unit_ref) continue;
                            char name[128] = {0}, unit[32] = {0};
                            if (!CFStringGetCString(name_ref, name, sizeof(name), kCFStringEncodingUTF8)) continue;
                            if (!CFStringGetCString(unit_ref, unit, sizeof(unit), kCFStringEncodingUTF8)) continue;
                            double sc = unit_scale(unit);
                            if (sc <= 0.0) continue;
                            int64_t raw = fn_ior_simple_int(item, 0);
                            if (raw < 0) raw = 0;
                            double watts = ((double)raw * sc) / dt;
                            if (strcmp(name, "CPU Energy") == 0) cpu_w = watts;
                            else if (strcmp(name, "GPU Energy") == 0) gpu_w = watts;
                            else if (is_indexed_prefix(name, "ANE")) ane_w += watts;
                            else if (is_indexed_prefix(name, "DRAM")) dram_w += watts;
                            else if (strncmp(name, "EACC", 4) == 0 && ends_with(name, "_CPU")) ecpu_w += watts;
                            else if (strncmp(name, "PACC", 4) == 0 && ends_with(name, "_CPU")) pcpu_w += watts;
                        }
                        pwr_ok = 1;
                    }
                    CFRelease(delta);
                }
            }
        } else if (dt > 3600.0) {
            CFDictionaryRef cur = fn_ior_create_samples(g_ior_sub, g_ior_sub_ch, NULL);
            if (cur) {
                CFRelease(g_ior_prev);
                g_ior_prev = cur;
                g_ior_prev_ts = now;
            }
        }
    }

    /* 4. SMC temps (M1-M4 expanded key tables) with IOHID fallback */
    static const char *cpu_keys[] = {
        "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0T",
        "Tp02", "Tp06", "Tp0A", "Tp0E", "Tp0I", "Tp0M", "Tp0Q", "Tp0U",
        "Tp0b", "Tp0f", "Tp0j", "Tp0n", "Tp0r",
        "Te05", "Te09", "Te0H", "Te0L", "Te0P", "Te0S",
        "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E"
    };
    double cpu_t_sum = 0.0, cpu_t_max = 0.0;
    int cpu_t_cnt = 0;
    for (size_t i = 0; i < sizeof(cpu_keys) / sizeof(cpu_keys[0]); i++) {
        double v = 0.0;
        if (smc_read_double(cpu_keys[i], &v) == 0 && v > 5.0 && v < 125.0) {
            cpu_t_sum += v;
            if (cpu_t_cnt == 0 || v > cpu_t_max) cpu_t_max = v;
            cpu_t_cnt++;
        }
    }
    double cpu_temp = (cpu_t_cnt > 0) ? (cpu_t_sum / cpu_t_cnt) : 0.0;
    int cpu_t_ok = (cpu_t_cnt > 0);

    static const char *gpu_keys[] = {"Tg05", "Tg0D", "Tg0L", "Tg0T", "Tg0f", "Tg0j", "Tg1b"};
    double gpu_t_sum = 0.0;
    int gpu_t_cnt = 0;
    for (size_t i = 0; i < sizeof(gpu_keys) / sizeof(gpu_keys[0]); i++) {
        double v = 0.0;
        if (smc_read_double(gpu_keys[i], &v) == 0 && v > 5.0 && v < 125.0) {
            gpu_t_sum += v;
            gpu_t_cnt++;
        }
    }
    double gpu_temp = (gpu_t_cnt > 0) ? (gpu_t_sum / gpu_t_cnt) : 0.0;
    int gpu_t_ok = (gpu_t_cnt > 0);

    if (!cpu_t_ok || !gpu_t_ok) {
        read_hid_thermals(&cpu_temp, &cpu_t_max, &cpu_t_ok, &gpu_temp, &gpu_t_ok);
    }

    static const char *skin_keys[] = {"Ts0P", "Ts1P"};
    double skin_t_sum = 0.0;
    int skin_t_cnt = 0;
    for (size_t i = 0; i < sizeof(skin_keys) / sizeof(skin_keys[0]); i++) {
        double v = 0.0;
        if (smc_read_double(skin_keys[i], &v) == 0 && v > 5.0 && v < 100.0) {
            skin_t_sum += v;
            skin_t_cnt++;
        }
    }

    int fan1_rpm = 0, fan2_rpm = 0, fan_rpm = 0;
    if (g_fan_count >= 1) {
        double f0 = 0.0;
        if (smc_read_double("F0Ac", &f0) == 0 && f0 >= 0.0) fan1_rpm = (int)llround(f0);
    }
    if (g_fan_count >= 2) {
        double f1 = 0.0;
        if (smc_read_double("F1Ac", &f1) == 0 && f1 >= 0.0) fan2_rpm = (int)llround(f1);
    }
    fan_rpm = (fan1_rpm > fan2_rpm) ? fan1_rpm : fan2_rpm;

    double sys_w = 0.0, pdtr_w = 0.0;
    int sys_w_ok = (smc_read_double("PSTR", &sys_w) == 0 && sys_w >= 0.0 && sys_w < 500.0);
    int pdtr_ok = (smc_read_double("PDTR", &pdtr_w) == 0 && pdtr_w >= 0.0 && pdtr_w < 500.0);

    double smc_tb0 = 0.0;
    int smc_tb0_ok = (smc_read_double("TB0T", &smc_tb0) == 0 && smc_tb0 > 0.0 && smc_tb0 < 90.0);

    /* 5. AGXAccelerator GPU stats (IOAccelerator fallback for future generations) */
    int gpu_load = 0, gpu_rend = 0, gpu_tiler = 0;
    double gpu_mem_mb = 0.0, gpu_alloc_mb = 0.0;
    io_service_t agx = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"));
    if (!agx) {
        agx = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    }
    if (agx) {
        CFDictionaryRef ps = (CFDictionaryRef)IORegistryEntryCreateCFProperty(
            agx, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
        if (ps && CFGetTypeID(ps) == CFDictionaryGetTypeID()) {
            int64_t v = 0;
            if (cf_get_i64(ps, CFSTR("Device Utilization %"), &v) == 0) gpu_load = (int)v;
            if (cf_get_i64(ps, CFSTR("Renderer Utilization %"), &v) == 0) gpu_rend = (int)v;
            if (cf_get_i64(ps, CFSTR("Tiler Utilization %"), &v) == 0) gpu_tiler = (int)v;
            if (cf_get_i64(ps, CFSTR("In use system memory"), &v) == 0) gpu_mem_mb = (double)v / (1024.0 * 1024.0);
            if (cf_get_i64(ps, CFSTR("Alloc system memory"), &v) == 0) gpu_alloc_mb = (double)v / (1024.0 * 1024.0);
        }
        if (ps) CFRelease(ps);
        IOObjectRelease(agx);
    }

    /* 6. AppleSmartBattery (optional: absent on desktop Macs) */
    int has_battery = 0, bat_pct = 0, ext_conn = 1, is_chg = 0, full_chg = 0, cycles = 0, adapter_w = 0;
    double bat_health = 100.0, bat_power = 0.0, bat_temp = 0.0, tel_sys_w = 0.0;
    int bat_temp_ok = 0, tel_sys_ok = 0, bat_pwr_ok = 0;

    io_service_t bat = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (bat) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(bat, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            int64_t v = 0, raw_max = 0, design = 0, volt = 0, amp = 0;
            if (cf_get_i64(props, CFSTR("CurrentCapacity"), &v) == 0) {
                bat_pct = (int)v;
                has_battery = 1;
            }
            cf_get_bool(props, CFSTR("ExternalConnected"), &ext_conn);
            cf_get_bool(props, CFSTR("IsCharging"), &is_chg);
            cf_get_bool(props, CFSTR("FullyCharged"), &full_chg);
            if (cf_get_i64(props, CFSTR("CycleCount"), &v) == 0) cycles = (int)v;
            if (cf_get_i64(props, CFSTR("AppleRawMaxCapacity"), &raw_max) == 0 &&
                cf_get_i64(props, CFSTR("DesignCapacity"), &design) == 0 && design > 0) {
                bat_health = (double)raw_max * 100.0 / (double)design;
                if (bat_health > 100.0) bat_health = 100.0;
            }
            if (cf_get_i64(props, CFSTR("Temperature"), &v) == 0 && v > 0) {
                bat_temp = (double)v / 100.0;
                bat_temp_ok = 1;
            }
            CFDictionaryRef ptd = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("PowerTelemetryData"));
            if (ptd && CFGetTypeID(ptd) == CFDictionaryGetTypeID()) {
                int64_t bp = 0, sl = 0;
                if (cf_get_i64(ptd, CFSTR("BatteryPower"), &bp) == 0) {
                    bat_power = (double)bp / 1000.0;
                    bat_pwr_ok = 1;
                }
                if (cf_get_i64(ptd, CFSTR("SystemLoad"), &sl) == 0 && sl >= 0) {
                    tel_sys_w = (double)sl / 1000.0;
                    tel_sys_ok = 1;
                }
            }
            if (!bat_pwr_ok &&
                cf_get_i64(props, CFSTR("Voltage"), &volt) == 0 &&
                cf_get_i64(props, CFSTR("InstantAmperage"), &amp) == 0) {
                bat_power = ((double)volt * (double)amp) / 1e6;
                bat_pwr_ok = 1;
            }
            if (ext_conn) {
                CFDictionaryRef ad = (CFDictionaryRef)CFDictionaryGetValue(props, CFSTR("AdapterDetails"));
                if (ad && CFGetTypeID(ad) == CFDictionaryGetTypeID()) {
                    int64_t aw = 0;
                    if (cf_get_i64(ad, CFSTR("Watts"), &aw) == 0 && aw > 0) adapter_w = (int)aw;
                }
            }
            CFRelease(props);
        }
        IOObjectRelease(bat);
    }

    if (!sys_w_ok && tel_sys_ok) { sys_w = tel_sys_w; sys_w_ok = 1; }
    if (!bat_temp_ok && smc_tb0_ok) { bat_temp = smc_tb0; bat_temp_ok = 1; }

    const char *power_source = (!has_battery || ext_conn) ? "AC" : "Battery";
    const char *battery_state = !has_battery ? "AC" :
                                (ext_conn ? (is_chg ? "Charging" : (full_chg ? "Full" : "Plugged In")) : "Discharging");

    /* 7. Built-in display brightness (optional: absent on desktop Macs) */
    int has_builtin_display = 0;
    int brightness = -1;
    CGDirectDisplayID builtin_id = 0;
    if (fn_ds_get_br && find_builtin_display(&builtin_id)) {
        float br = 0.0f;
        if (fn_ds_get_br(builtin_id, &br) == 0 && isfinite(br)) {
            if (br < 0.0f) br = 0.0f;
            if (br > 1.0f) br = 1.0f;
            brightness = (int)llround((double)br * 100.0);
            has_builtin_display = 1;
        }
    }

    /* 8. CoreAudio volume & mute */
    int volume = -1, mute = 0;
    AudioDeviceID dev = kAudioObjectUnknown;
    if (ca_get_default_output(&dev) == 0) {
        Float32 vol = 0.0f;
        UInt32 vsz = sizeof(vol);
        AudioObjectPropertyAddress addr_vmvc = {
            fourcc("vmvc"),
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(dev, &addr_vmvc, 0, NULL, &vsz, &vol) == noErr) {
            if (isfinite(vol)) {
                if (vol < 0.0f) vol = 0.0f;
                if (vol > 1.0f) vol = 1.0f;
                volume = (int)llround((double)vol * 100.0);
            }
        } else {
            AudioObjectPropertyAddress addr_ch1 = {
                kAudioDevicePropertyVolumeScalar,
                kAudioDevicePropertyScopeOutput,
                1
            };
            vsz = sizeof(vol);
            if (AudioObjectGetPropertyData(dev, &addr_ch1, 0, NULL, &vsz, &vol) == noErr && isfinite(vol)) {
                if (vol < 0.0f) vol = 0.0f;
                if (vol > 1.0f) vol = 1.0f;
                volume = (int)llround((double)vol * 100.0);
            }
        }

        UInt32 mval = 0, msz = sizeof(mval);
        AudioObjectPropertyAddress addr_mute = {
            kAudioDevicePropertyMute,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(dev, &addr_mute, 0, NULL, &msz, &mval) == noErr) {
            mute = (mval != 0) ? 1 : 0;
        }
    }

    /* 9. Low power mode */
    int lpm = read_low_power_mode();

    /* 10. Disk usage */
    double disk_pct = 0.0, disk_used_gb = 0.0, disk_free_gb = 0.0, disk_total_gb = 0.0;
    struct statvfs st;
    if (statvfs("/", &st) == 0 && st.f_blocks > 0) {
        double total = (double)st.f_blocks * (double)st.f_frsize;
        double avail = (double)st.f_bavail * (double)st.f_frsize;
        double used = total - avail;
        disk_total_gb = total / (1024.0 * 1024.0 * 1024.0);
        disk_free_gb = avail / (1024.0 * 1024.0 * 1024.0);
        disk_used_gb = used / (1024.0 * 1024.0 * 1024.0);
        disk_pct = used * 100.0 / total;
    }

    /* 11. Uptime & loadavg */
    char uptime_str[64] = "?";
    if (g_boot_sec > 0) {
        time_t now_t = time(NULL);
        long diff = (long)(now_t - g_boot_sec);
        if (diff < 0) diff = 0;
        long days = diff / 86400;
        long hrs = (diff % 86400) / 3600;
        long mins = (diff % 3600) / 60;
        if (days > 0) snprintf(uptime_str, sizeof(uptime_str), "%ldd %ldh", days, hrs);
        else if (hrs > 0) snprintf(uptime_str, sizeof(uptime_str), "%ldh %ldm", hrs, mins);
        else snprintf(uptime_str, sizeof(uptime_str), "%ldm", mins);
    }
    double loads[3] = {0.0, 0.0, 0.0};
    getloadavg(loads, 3);

    char hw_esc[192], cpu_esc[192];
    json_escape(g_hw_model, hw_esc, sizeof(hw_esc));
    json_escape(g_cpu_brand, cpu_esc, sizeof(cpu_esc));

    pthread_mutex_unlock(&g_lock);

    int n = snprintf(
        buf, buf_len,
        "{"
        "\"hw_model\":\"%s\","
        "\"cpu_brand\":\"%s\","
        "\"has_fan\":%s,"
        "\"fan_count\":%d,"
        "\"has_battery\":%s,"
        "\"has_builtin_display\":%s,"
        "\"cpu_load\":%.1f,"
        "\"gpu_load\":%d,"
        "\"gpu_renderer_pct\":%d,"
        "\"gpu_tiler_pct\":%d,"
        "\"gpu_mem_mb\":%.1f,"
        "\"gpu_alloc_mb\":%.1f,"
        "\"memory_usage\":%.1f,"
        "\"mem_used_gb\":%.2f,"
        "\"mem_total_gb\":%.1f,"
        "\"mem_active_gb\":%.2f,"
        "\"mem_wired_gb\":%.2f,"
        "\"mem_compressed_gb\":%.2f,"
        "\"mem_cached_gb\":%.2f,"
        "\"cpu_power\":%.2f,"
        "\"gpu_power\":%.2f,"
        "\"ane_power\":%.2f,"
        "\"dram_power\":%.2f,"
        "\"ecpu_power\":%.2f,"
        "\"pcpu_power\":%.2f,"
        "\"system_power\":%.1f,"
        "\"adapter_dc_power\":%.1f,"
        "\"telemetry_system_w\":%.1f,"
        "\"cpu_temp\":%.1f,"
        "\"cpu_temp_max\":%.1f,"
        "\"gpu_temp\":%.1f,"
        "\"skin_temp\":%.1f,"
        "\"fan1_rpm\":%d,"
        "\"fan2_rpm\":%d,"
        "\"fan_rpm\":%d,"
        "\"fan1_max\":%d,"
        "\"fan2_max\":%d,"
        "\"battery_level\":%d,"
        "\"external_connected\":%s,"
        "\"is_charging\":%s,"
        "\"fully_charged\":%s,"
        "\"power_source\":\"%s\","
        "\"battery_state\":\"%s\","
        "\"battery_cycles\":%d,"
        "\"battery_health\":%.1f,"
        "\"battery_power\":%.2f,"
        "\"battery_temp\":%.1f,"
        "\"adapter_watts\":%d,"
        "\"brightness\":%d,"
        "\"volume\":%d,"
        "\"mute\":%s,"
        "\"low_power_mode\":%s,"
        "\"disk_usage\":%.1f,"
        "\"disk_used_gb\":%.1f,"
        "\"disk_free_gb\":%.1f,"
        "\"disk_total_gb\":%.1f,"
        "\"uptime\":\"%s\","
        "\"load_1m\":%.2f,"
        "\"load_5m\":%.2f,"
        "\"load_15m\":%.2f,"
        "\"_ok\":{\"cpu\":%d,\"mem\":%d,\"pwr\":%d,\"sys_w\":%d,\"pdtr\":%d,\"cpu_t\":%d,\"gpu_t\":%d,\"skin_t\":%d,\"bat\":%d,\"bat_p\":%d,\"bat_t\":%d}"
        "}",
        hw_esc, cpu_esc,
        (g_fan_count > 0) ? "true" : "false", g_fan_count,
        has_battery ? "true" : "false",
        has_builtin_display ? "true" : "false",
        cpu_load,
        gpu_load, gpu_rend, gpu_tiler, gpu_mem_mb, gpu_alloc_mb,
        mem_pct, mem_used_gb, mem_total_gb, mem_active_gb, mem_wired_gb, mem_comp_gb, mem_cached_gb,
        cpu_w, gpu_w, ane_w, dram_w, ecpu_w, pcpu_w,
        sys_w, pdtr_w, tel_sys_w,
        cpu_temp, cpu_t_max, gpu_temp,
        (skin_t_cnt > 0) ? (skin_t_sum / skin_t_cnt) : 0.0,
        fan1_rpm, fan2_rpm, fan_rpm, g_fan1_max, g_fan2_max,
        bat_pct,
        ext_conn ? "true" : "false",
        is_chg ? "true" : "false",
        full_chg ? "true" : "false",
        power_source, battery_state,
        cycles, bat_health, bat_power, bat_temp, adapter_w,
        brightness, volume,
        mute ? "true" : "false",
        lpm ? "true" : "false",
        disk_pct, disk_used_gb, disk_free_gb, disk_total_gb,
        uptime_str, loads[0], loads[1], loads[2],
        cpu_ok, mem_ok, pwr_ok, sys_w_ok, pdtr_ok,
        cpu_t_ok, gpu_t_ok, (skin_t_cnt > 0) ? 1 : 0,
        has_battery, bat_pwr_ok, bat_temp_ok
    );

    if (n < 0 || (size_t)n >= buf_len) return -3;
    return 0;
}
