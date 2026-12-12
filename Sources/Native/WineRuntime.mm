// SPDX-License-Identifier: GPL-3.0-or-later
// AirmaiDX host for Madeira's statically linked Wine and DXMT.
#include <TargetConditionals.h>
#include <atomic>
#include <cstdint>
#include <string>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach/mach.h>

// Inspect the installed signature, which may differ from the exported IPA.
extern "C" int airmai_signing_entitlement(const char *key, const char *arrayValue) {
    using CreateTask = CFTypeRef (*)(CFAllocatorRef);
    using CopyValue = CFTypeRef (*)(CFTypeRef, CFStringRef, CFErrorRef *);
    static auto create = reinterpret_cast<CreateTask>(dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf"));
    static auto copy = reinterpret_cast<CopyValue>(dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement"));
    if (!create || !copy || !key) return -1;
    CFTypeRef task = create(kCFAllocatorDefault);
    if (!task) return -1;
    CFErrorRef error = nullptr;
    CFTypeRef value = copy(task, (__bridge CFStringRef)[NSString stringWithUTF8String:key], &error);
    int result = 0;
    if (value) {
        if (arrayValue && CFGetTypeID(value) == CFArrayGetTypeID()) {
            result = CFArrayContainsValue(static_cast<CFArrayRef>(value),
                CFRangeMake(0, CFArrayGetCount(static_cast<CFArrayRef>(value))),
                (__bridge CFStringRef)[NSString stringWithUTF8String:arrayValue]) ? 1 : 0;
        } else if (!arrayValue && CFGetTypeID(value) == CFBooleanGetTypeID()) {
            result = CFBooleanGetValue(static_cast<CFBooleanRef>(value)) ? 1 : 0;
        }
        CFRelease(value);
    } else if (error && CFErrorGetCode(error) != -34018) {
        result = -1;
    }
    if (error) CFRelease(error);
    CFRelease(task);
    return result;
}

extern "C" uint64_t airmai_process_address_limit(void) {
    task_vm_info_data_t info = {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) != KERN_SUCCESS)
        return 0;
    return info.max_address;
}

extern "C" __attribute__((noinline)) void airmai_wine_probe_entry(void) {
    asm volatile("" ::: "memory");
}

#if defined(AIRMAI_ENABLE_WINE) && !TARGET_OS_SIMULATOR
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <netdb.h>
#include <poll.h>
#include <chrono>
#include <thread>
#include <libkern/OSCacheControl.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include "../../Engine/Madeira/app/Madeira/WineServerBridge.h"
#include "../../Engine/Madeira/app/Madeira/WineProcessBridge.h"
extern "C" {
#include "../../Engine/Madeira/app/Madeira/IOSDisplayShim.h"
}

extern "C" void ios_dump_all_thread_stacks(void);

static std::atomic<bool> session_started{false};
static std::atomic<bool> pool_ready{false};
static std::atomic<bool> layer_ready{false};

// Wine's iOS wineserver stores its socket and lock files below
// WINEPREFIX/.wineserver. It refuses to start when a stale directory has
// group/other permission bits, which can happen after a prefix is extracted
// from an archive or restored by Files. This directory is transient state;
// remove it before a new app-owned session and let wineserver recreate it
// with 0700. Refuse symlinks and foreign ownership so a bad prefix cannot
// make the launcher remove anything outside its own directory.
static int airmai_prepare_wineserver_state(const char *prefix) {
    if (!prefix || !prefix[0]) return -7;

    struct stat prefix_info = {};
    if (lstat(prefix, &prefix_info) != 0) {
        return errno == ENOENT ? 0 : -7;
    }
    if (!S_ISDIR(prefix_info.st_mode) || S_ISLNK(prefix_info.st_mode) ||
        prefix_info.st_uid != getuid()) return -7;

    NSString *prefix_path = [NSString stringWithUTF8String:prefix];
    if (!prefix_path) return -7;
    NSString *server_path = [prefix_path stringByAppendingPathComponent:@".wineserver"];
    const char *server = server_path.fileSystemRepresentation;
    struct stat server_info = {};
    if (lstat(server, &server_info) != 0) {
        return errno == ENOENT ? 0 : -7;
    }
    if (!S_ISDIR(server_info.st_mode) || S_ISLNK(server_info.st_mode) ||
        server_info.st_uid != getuid()) return -7;

    // Repair the directory itself before removing its stale contents. The
    // parent is app-owned, so this does not grant access to other users.
    if (chmod(server, 0700) != 0) return -8;
    NSError *error = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:server_path error:&error]) return -8;
    return 0;
}

// Readable directly with SBProcess.ReadMemory after Wine takes ownership of
// its Mach exception ports. No injected Objective-C expression is required.
extern "C" {
__attribute__((used, visibility("default"))) char airmai_debug_report[16384] = {};
__attribute__((used, visibility("default"))) char airmai_debug_log_tail[65536] = {};
static char debug_log_path[1024] = {};
void airmai_wine_update_debug_log(void) {
    if (!debug_log_path[0]) return;
    int file = open(debug_log_path, O_RDONLY);
    if (file < 0) return;
    struct stat info;
    if (fstat(file, &info) == 0) {
        const off_t offset = info.st_size > 65535 ? info.st_size - 65535 : 0;
        const ssize_t count = pread(file, airmai_debug_log_tail, 65535, offset);
        if (count >= 0) airmai_debug_log_tail[count] = 0;
    }
    close(file);
}
void airmai_wine_publish_report(const char *report) {
    if (!report) return;
    snprintf(airmai_debug_report, sizeof(airmai_debug_report), "%s", report);
}
}

// Route pointer events through Wine's iOS driver. Airmai supplies its own
// touch surface rather than Madeira's HardwareInput Swift UI integration.
extern "C" int winios_mouse_routing_enabled(void) { return 1; }

// This build targets Unity D3D11 through DXMT's open-source DXBC compiler.
// Do not silently pull Apple's separate D3D12 converter into the executable.
extern "C" int madeira_ir_convert(void *) {
    fprintf(stderr, "[AirmaiDX] D3D12 shader conversion is unavailable in this D3D11 runtime.\n");
    return static_cast<int>(0xC0000002u); // STATUS_NOT_IMPLEMENTED
}

extern "C" uint64_t airmai_wine_physical_footprint(void) {
    task_vm_info_data_t memory = {};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&memory), &count) != KERN_SUCCESS)
        return 0;
    return memory.phys_footprint;
}
extern "C" uint64_t airmai_wine_memory_headroom(void) { return os_proc_available_memory(); }
extern "C" bool airmai_wine_available(void) { return true; }
extern "C" bool airmai_wine_pool_ready(void) { return pool_ready.load(); }

// Use the same byte-preserving TCP transport as the macOS runtime for
// the configured MuNET HTTP endpoint. The listener is local and ephemeral.
struct AuthRelayTransfer {
    size_t bytes = 0;
    int error = 0;
    unsigned httpStatus = 0;
};

static AuthRelayTransfer forwardAuthBytes(int source, int destination, bool isResponse = false) {
    AuthRelayTransfer transfer;
    char buffer[8192];
    char prefix[12];
    size_t prefixLength = 0;
    for (;;) {
        ssize_t count = recv(source, buffer, sizeof(buffer), 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            if (count < 0) transfer.error = errno;
            break;
        }
        if (isResponse && prefixLength < sizeof(prefix)) {
            const size_t remaining = sizeof(prefix) - prefixLength;
            const size_t copied = remaining < static_cast<size_t>(count) ? remaining : count;
            memcpy(prefix + prefixLength, buffer, copied);
            prefixLength += copied;
            if (prefixLength == sizeof(prefix) && !memcmp(prefix, "HTTP/", 5) && prefix[8] == ' ') {
                for (size_t i = 9; i < sizeof(prefix); ++i) {
                    if (prefix[i] < '0' || prefix[i] > '9') {
                        transfer.httpStatus = 0;
                        break;
                    }
                    transfer.httpStatus = transfer.httpStatus * 10 + prefix[i] - '0';
                }
            }
        }
        const char *next = buffer;
        while (count > 0) {
            ssize_t sent = send(destination, next, count, 0);
            if (sent < 0 && errno == EINTR) continue;
            if (sent <= 0) {
                transfer.error = sent < 0 ? errno : EPIPE;
                break;
            }
            transfer.bytes += sent;
            next += sent;
            count -= sent;
        }
        if (transfer.error) break;
    }
    if (transfer.error) {
        shutdown(destination, SHUT_RDWR);
    } else {
        // Give Winsock time to dequeue the response before signaling EOF,
        // as in the macOS relay. The HTTP payload is forwarded as it arrives.
        if (isResponse && transfer.bytes) std::this_thread::sleep_for(std::chrono::seconds(1));
        shutdown(destination, SHUT_WR);
    }
    return transfer;
}

static void configureAuthSocket(int socket) {
    const int enabled = 1;
    const timeval timeout = {15, 0};
    setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
    setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

static int openAuthOrigin(sockaddr_in origin) {
    int upstream = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (upstream < 0) return -1;
    configureAuthSocket(upstream);
    const int flags = fcntl(upstream, F_GETFL, 0);
    int error = 0;
    if (flags < 0 || fcntl(upstream, F_SETFL, flags | O_NONBLOCK) < 0) {
        error = errno;
    } else if (connect(upstream, reinterpret_cast<const sockaddr *>(&origin), sizeof(origin)) < 0) {
        error = errno;
        if (error == EINPROGRESS) {
            pollfd ready = {upstream, POLLOUT, 0};
            const int result = poll(&ready, 1, 10000);
            socklen_t length = sizeof(error);
            if (result <= 0) error = result == 0 ? ETIMEDOUT : errno;
            else if (getsockopt(upstream, SOL_SOCKET, SO_ERROR, &error, &length) < 0) error = errno;
        }
    }
    if (!error && fcntl(upstream, F_SETFL, flags) < 0) error = errno;
    if (!error) return upstream;
    close(upstream);
    errno = error;
    return -1;
}

static unsigned startAuthRelay(sockaddr_in origin) {
    int listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listener < 0) return 0;
    sockaddr_in local = {};
    local.sin_len = sizeof(local);
    local.sin_family = AF_INET;
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t size = sizeof(local);
    if (bind(listener, reinterpret_cast<const sockaddr *>(&local), sizeof(local)) < 0 ||
        getsockname(listener, reinterpret_cast<sockaddr *>(&local), &size) < 0 ||
        listen(listener, 4) < 0) {
        close(listener);
        return 0;
    }

    origin.sin_port = htons(80);
    std::thread([listener, origin] {
        for (;;) {
            int client = accept(listener, nullptr, nullptr);
            if (client < 0 && errno == EINTR) continue;
            if (client < 0) break;
            configureAuthSocket(client);
            int upstream = openAuthOrigin(origin);
            if (upstream < 0) {
                dprintf(STDERR_FILENO, "[airmai-network] MuNET relay origin connect errno=%d\n", errno);
                close(client);
                continue;
            }
            AuthRelayTransfer request;
            std::thread upload([&request, client, upstream] { request = forwardAuthBytes(client, upstream); });
            const auto response = forwardAuthBytes(upstream, client, true);
            upload.join();
            dprintf(STDERR_FILENO, "[airmai-network] MuNET relay transfer request=%zu response=%zu http=%u errors=%d/%d\n",
                    request.bytes, response.bytes, response.httpStatus, request.error, response.error);
            close(upstream);
            close(client);
        }
        close(listener);
    }).detach();
    return ntohs(local.sin_port);
}

extern "C" void airmai_wine_configure_network(const char *game, const char *aime) {
    if (session_started.load()) return;
    if ((game && *game) || (aime && *aime)) setenv("AIRMAI_IOS_ICMP", "1", 1);
    else unsetenv("AIRMAI_IOS_ICMP");
    unsetenv("AIRMAI_AUTH_ENDPOINTS");
    if (game && *game) {
        setenv("AIRMAI_DNS_GAME_HOST", game, 1);
    } else unsetenv("AIRMAI_DNS_GAME_HOST");
    // The HTTP relay is specific to the tested MuNET authentication route.
    if (game && !strcmp(game, "play.mumur.net")) {
        addrinfo hints = {};
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_STREAM;
        addrinfo *addresses = nullptr;
        if (getaddrinfo(game, nullptr, &hints, &addresses) == 0) {
            std::string list;
            for (const addrinfo *entry = addresses; entry && list.size() < 240; entry = entry->ai_next) {
                if (!entry->ai_addr || entry->ai_addrlen < sizeof(sockaddr_in)) continue;
                const auto *ipv4 = reinterpret_cast<const sockaddr_in *>(entry->ai_addr);
                const uint32_t host = ntohl(ipv4->sin_addr.s_addr);
                if (!host || (host >> 24) == 127 || (host >> 28) >= 14 ||
                    (host & 0xfffe0000u) == 0xc6120000u) continue;
                char key[10];
                snprintf(key, sizeof(key), "%08x:", ipv4->sin_addr.s_addr);
                if (list.find(key) != std::string::npos) continue;
                const unsigned port = startAuthRelay(*ipv4);
                if (!port) continue;
                char record[16];
                snprintf(record, sizeof(record), "%s%05u,", key, port);
                list += record;
            }
            freeaddrinfo(addresses);
            if (!list.empty()) setenv("AIRMAI_AUTH_ENDPOINTS", list.c_str(), 1);
        }
    }
    if (aime && *aime) setenv("AIRMAI_DNS_AIME_HOST", aime, 1);
    else unsetenv("AIRMAI_DNS_AIME_HOST");
}

extern "C" void airmai_wine_configure_game(const char *workdir, const char *command) {
    if (session_started.load() || !workdir || !command) return;
    setenv("AIRMAIDX_WORKDIR", workdir, 1);
    setenv("AIRMAIDX_GAME_COMMAND", command, 1);
    // Segatools inject writes to its suspended child. Madeira keeps this
    // opt-in disabled for other clients; enable only our managed HDD session.
    setenv("MADEIRA_LOCAL_PROCESS_WRITE", "1", 1);
    setenv("MADEIRA_HONOR_START_SUSPEND", "1", 1);
    setenv("MADEIRA_X64_RWX_PLAIN", "1", 1);
    // Required by the pinned translator's Mono backpatch helper. The adapter
    // checks exact instruction identity, mutex owner and page protection.
    setenv("AIRMAI_MONO_NATIVE_STORE", "1", 0);
    // Madeira's default profilers suspend guest threads in bursts even with
    // WINEDEBUG=-all. Its lean mode also backs off task-wide malloc checks
    // and VM map walks. Keep both out of normal rhythm-game timing; developer
    // sessions can still explicitly opt back in before starting Wine.
    setenv("MADEIRA_PROBES", "0", 0);
    setenv("MADEIRA_LEAN_DIAG", "1", 0);
    // Let Wine leave more of a constrained task map available to Unity and Metal.
    setenv("AIRMAI_COMPACT_FEX_ARENA", "1", 0);
    std::string config = std::string(workdir) + "\\segatools.ini";
    setenv("SEGATOOLS_CONFIG_PATH", config.c_str(), 1);
}

// Called only by the debugger, after it has allocated and primed the RX pages.
extern "C" int64_t airmai_wine_pool_prepare(uint64_t address, uint64_t size) {
    if (!address || size < 64 * 1024 * 1024 || size > 1024ull * 1024 * 1024 || pool_ready.load()) return -1;
    vm_address_t alias = 0;
    vm_prot_t current = 0, maximum = 0;
    kern_return_t error = vm_remap(mach_task_self(), &alias, size, 0,
        VM_FLAGS_ANYWHERE, mach_task_self(), address, FALSE,
        &current, &maximum, VM_INHERIT_NONE);
    if (error != KERN_SUCCESS) return -1000 - error;
    error = vm_protect(mach_task_self(), alias, size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (error != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), alias, size);
        return -2000 - error;
    }
    // Verify an app-written instruction on the debugger-primed pages too.
    const uint32_t code[] = {0xD503245F, 0x52800540, 0xD65F03C0};
    memcpy(reinterpret_cast<void *>(alias), code, sizeof(code));
    sys_icache_invalidate(reinterpret_cast<void *>(address), sizeof(code));
    if (reinterpret_cast<int (*)(void)>(address)() != 42) return -3;
    char value[32];
    snprintf(value, sizeof(value), "%llx", address); setenv("WINE_IOS_JIT_RX", value, 1);
    snprintf(value, sizeof(value), "%lx", alias); setenv("WINE_IOS_JIT_RW", value, 1);
    snprintf(value, sizeof(value), "%llx", size); setenv("WINE_IOS_JIT_SIZE", value, 1);
    pool_ready.store(true);
    return 1;
}

__attribute__((naked, noinline)) static uint64_t local_jit_region(uint64_t, uint64_t) {
    __asm__("mov x16, #1\n brk #0xf00d\n ret");
}
__attribute__((naked, noinline)) static void local_jit_detach(void) {
    __asm__("mov x16, #0\n brk #0xf00d\n ret");
}

// Only called after the separate on-device helper has attached. No debugger
// expressions or hundreds of MiB of Mac-to-phone writes are involved.
extern "C" int64_t airmai_local_jit_prepare(void) {
    if (pool_ready.load()) return 1;
    struct kinfo_proc info = {};
    size_t size = sizeof(info);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, nullptr, 0) || !(info.kp_proc.p_flag & P_TRACED)) return -4;
    const uint64_t length = 512ull * 1024 * 1024;
    const uint64_t address = local_jit_region(0, length);
    const int64_t result = address ? airmai_wine_pool_prepare(address, length) : -5;
    local_jit_detach();
    return result;
}

extern "C" int airmai_wine_start(const char *prefix, const char *executable, const char *arguments,
                                  const char *workdir, int width, int height) {
    if (!pool_ready.load() || !prefix || !executable || width <= 0 || height <= 0) return -1;
    if (session_started.exchange(true)) return -2; // Wine globals need a fresh app process per experiment.
    @autoreleasepool {
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        snprintf(debug_log_path, sizeof(debug_log_path), "%s/madeira-log.txt", documents.UTF8String);
        // Keep each run readable and bounded for diagnostics. Wine opens its
        // log below; rotate before any of those file descriptors exist.
        NSString *log = [documents stringByAppendingPathComponent:@"madeira-log.txt"];
        NSString *previous = [documents stringByAppendingPathComponent:@"madeira-log-previous.txt"];
        NSFileManager *files = NSFileManager.defaultManager;
        if ([files fileExistsAtPath:log]) {
            [files removeItemAtPath:previous error:nil];
            [files moveItemAtPath:log toPath:previous error:nil];
        }
        setenv("MADEIRA_DOCS_DIR", documents.UTF8String, 1);
        setenv("MADEIRA_EXE", executable, 1);
        setenv("MADEIRA_ARGS", arguments ? arguments : "", 1);
        setenv("MADEIRA_WORKDIR", workdir ? workdir : "", 1);
        setenv("MADEIRA_NO_STEAM_IDENTITY", "1", 1);
        setenv("MADEIRA_ENV_LOCKED", "MADEIRA_EXE,MADEIRA_ARGS,MADEIRA_WORKDIR,MADEIRA_NO_STEAM_IDENTITY,MADEIRA_SCREEN_W,MADEIRA_SCREEN_H", 1);
        setenv("WINEDEBUG", "-all", 1);
        char value[32];
        snprintf(value, sizeof(value), "%d", width); setenv("MADEIRA_SCREEN_W", value, 1);
        snprintf(value, sizeof(value), "%d", height); setenv("MADEIRA_SCREEN_H", value, 1);
        const int wineserver_state = airmai_prepare_wineserver_state(prefix);
        if (wineserver_state != 0) return wineserver_state;
        if (wineserver_start(prefix) != 0) return -4;
        for (int attempt = 0; attempt < 3000; ++attempt) {
            if (wineserver_is_ready()) {
                const int result = wine_process_start(prefix);
                // Explicit test-run opt-in. Sample once from a host queue even
                // when the guest main thread is parked before its second frame.
                const char *stacks = getenv("AIRMAI_STARTUP_STACKS");
                if (result == 0 && stacks && !strcmp(stacks, "1")) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC),
                        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                            if (!wine_process_is_running()) return;
                            ios_dump_all_thread_stacks();
                        });
                }
                return result;
            }
            if (!wineserver_is_running()) return -5;
            usleep(10000);
        }
        return -6;
    }
}

extern "C" void airmai_wine_set_layer(void *layer) {
    madeira_display_set_layer((__bridge CAMetalLayer *)layer);
    layer_ready.store(layer != nullptr);
}
extern "C" bool airmai_wine_has_layer(void) { return layer_ready.load(); }
extern "C" int airmai_wine_is_running(void) { return wine_process_is_running(); }
extern "C" int airmai_wine_exit_code(void) { return wine_process_exit_code(); }
extern "C" uint64_t madeira_frame_count(void);
extern "C" uint64_t airmai_wine_frame_count(void) { return madeira_frame_count(); }
#else
extern "C" uint64_t airmai_wine_physical_footprint(void) { return 0; }
extern "C" uint64_t airmai_wine_memory_headroom(void) { return 0; }
extern "C" bool airmai_wine_available(void) { return false; }
extern "C" bool airmai_wine_pool_ready(void) { return false; }
extern "C" int64_t airmai_local_jit_prepare(void) { return -998; }
extern "C" void airmai_wine_configure_game(const char *, const char *) {}
extern "C" void airmai_wine_configure_network(const char *, const char *) {}
extern "C" int64_t airmai_wine_pool_prepare(uint64_t, uint64_t) { return -998; }
extern "C" int airmai_wine_start(const char *, const char *, const char *, const char *, int, int) { return -998; }
extern "C" void airmai_wine_set_layer(void *) {}
extern "C" bool airmai_wine_has_layer(void) { return false; }
extern "C" int airmai_wine_is_running(void) { return 0; }
extern "C" int airmai_wine_exit_code(void) { return -998; }
extern "C" uint64_t airmai_wine_frame_count(void) { return 0; }
extern "C" void airmai_wine_publish_report(const char *) {}
extern "C" void airmai_wine_update_debug_log(void) {}
#endif
