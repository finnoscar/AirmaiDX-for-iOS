// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira FEX bridge and optional developer probes (see Engine/Madeira/LICENSE).
// LLDB supplies the RX region. No pairing credentials or BRK protocol are used.
#include <TargetConditionals.h>
#include <atomic>
#include <cstdint>

// A real C entry point: Swift direct calls bypass @_cdecl export thunks.
extern "C" __attribute__((noinline)) void airmai_jit_probe_entry(void) {
    asm volatile("" ::: "memory");
}
extern "C" __attribute__((noinline)) void airmai_fex_probe_entry(void) {
    asm volatile("" ::: "memory");
}

#if !TARGET_OS_SIMULATOR && (defined(AIRMAI_ENABLE_WINE) || (defined(DEBUG) && DEBUG))
#include <sys/sysctl.h>
#include <unistd.h>
#include "../../Engine/Madeira/app/Madeira/FEXBridge.mm"

extern "C" bool jit_check_debugged(void) {
    kinfo_proc info{};
    size_t length = sizeof(info);
    int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(name, 4, &info, &length, nullptr, 0) == 0
        && (info.kp_proc.p_flag & P_TRACED) != 0;
}

#endif

#if defined(DEBUG) && DEBUG && !TARGET_OS_SIMULATOR
static std::atomic<int64_t> probe_result{-999};
static std::atomic<bool> probe_started{false};
static void *probe_rx = nullptr;
static size_t probe_size = 0;

// Isolate the device's executable-page policy before starting FEX threads.
static void *dualmap_rx = nullptr;
static void *dualmap_rw = nullptr;
extern "C" int64_t airmai_dualmap_probe_prepare(uint64_t address) {
    if (!address || dualmap_rx) return -1;
    vm_address_t alias = 0;
    vm_prot_t current = 0, maximum = 0;
    kern_return_t error = vm_remap(mach_task_self(), &alias, 0x4000, 0,
        VM_FLAGS_ANYWHERE, mach_task_self(), address, FALSE,
        &current, &maximum, VM_INHERIT_NONE);
    if (error != KERN_SUCCESS) return -1000 - error;
    error = vm_protect(mach_task_self(), alias, 0x4000, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (error != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), alias, 0x4000);
        return -2000 - error;
    }
    dualmap_rx = reinterpret_cast<void *>(address);
    dualmap_rw = reinterpret_cast<void *>(alias);
    const uint32_t code[] = {0xD503245F, 0x52800540, 0xD65F03C0};
    memcpy(dualmap_rw, code, sizeof(code));
    sys_icache_invalidate(dualmap_rx, sizeof(code));
    return memcmp(dualmap_rx, code, sizeof(code)) == 0 ? 1 : -3;
}

extern "C" int64_t airmai_dualmap_probe_execute(void) {
    if (!dualmap_rx) return -1;
    return reinterpret_cast<int64_t (*)(void)>(dualmap_rx)();
}

extern "C" void *jit26_prepare_region(void *address, size_t length) {
    if (address != nullptr || length > probe_size) return nullptr;
    return probe_rx;
}

extern "C" int64_t airmai_fex_probe_run(uint64_t address, uint64_t size) {
    // The bridge owns a process-wide FEX context. Run at most once per process.
    if (probe_started.exchange(true)) return probe_result.load();
    if (!jit_check_debugged() || address == 0 || size != 64 * 1024 * 1024) {
        probe_result.store(-10);
        return -10;
    }
    probe_rx = reinterpret_cast<void *>(address);
    probe_size = size;
    probe_result.store(-997); // An interrupted LLDB expression must not look untested.
    int64_t value = fex_test_execute(); // Embedded x86-64 Hello World, exit(0).
    probe_result.store(value);
    return value;
}

extern "C" int64_t airmai_fex_probe_result(void) { return probe_result.load(); }
extern "C" bool airmai_fex_probe_available(void) { return true; }
#else
#if defined(AIRMAI_ENABLE_WINE) && !TARGET_OS_SIMULATOR
// The game host provides its RX pool through WineRuntime.mm. The stand-alone
// FEX probe allocator is unavailable outside developer builds.
extern "C" void *jit26_prepare_region(void *, size_t) { return nullptr; }
#endif
extern "C" int64_t airmai_fex_probe_run(uint64_t, uint64_t) { return -998; }
extern "C" int64_t airmai_fex_probe_result(void) { return -999; }
extern "C" bool airmai_fex_probe_available(void) { return false; }
#endif
