// Self-authored, opt-in Mono JIT diagnostics. No game or managed assembly edits.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <string.h>
#include <stdio.h>

static HANDLE output = INVALID_HANDLE_VALUE;
static volatile LONG events;
static char *(__cdecl *method_name)(void *, int);
static void (__cdecl *mono_release)(void *);

static BOOL starts_with(const char *name, const char *prefix) { return !strncmp(name, prefix, strlen(prefix)); }
static BOOL selected_call(const char *name) {
    if (strstr(name, ":get_") || strstr(name, ":set_") || strstr(name, "/<>")) return FALSE;
    return starts_with(name, "MelonLoader.Core:") ||
        (starts_with(name, "MelonLoader.Fixes.") && strstr(name, ":Install")) ||
        starts_with(name, "MelonLoader.MelonCompatibilityLayer:") ||
        starts_with(name, "MelonLoader.Modules.MelonModule") ||
        starts_with(name, "MelonLoader.CompatibilityLayers.") ||
        starts_with(name, "MelonLoader.NativeUtils.") ||
        starts_with(name, "MelonLoader.MelonPreferences:") ||
        starts_with(name, "MelonLoader.Preferences.") ||
        starts_with(name, "MelonLoader.MelonEvent") ||
        starts_with(name, "MelonLoader.MelonHandler:") ||
        starts_with(name, "bHaptics");
}

static void line(const char *phase, void *method) {
    if (!strncmp(phase, "JIT", 3)) return; // JIT-only evidence is already captured; focus on execution.
    if (!method_name || !mono_release || output == INVALID_HANDLE_VALUE) return;
    char *name = method_name(method, 1);
    if (!name) return;
    if (selected_call(name) && InterlockedIncrement(&events) <= 10000) {
        char text[2048]; DWORD written;
        int length = snprintf(text, sizeof(text), "[%s tid=%lu] %.1900s\r\n", phase, GetCurrentThreadId(), name);
        if (length > 0 && length < sizeof(text)) WriteFile(output, text, length, &written, NULL);
        FlushFileBuffers(output);
    }
    mono_release(name);
}
static void __cdecl jit_begin(void *profiler, void *method) { line("JIT-BEGIN", method); }
static void __cdecl jit_done(void *profiler, void *method, void *info) { line("JIT-DONE", method); }
static unsigned __cdecl call_filter(void *profiler, void *method) {
    if (!method_name || !mono_release) return 0;
    char *name = method_name(method, 0);
    if (!name) return 0;
    BOOL selected = selected_call(name);
    mono_release(name);
    // Official Mono 2018 profiler flags: ENTER, LEAVE, EXCEPTION_LEAVE.
    return selected ? (1u << 1) | (1u << 3) | (1u << 6) : 0;
}
static void __cdecl entered(void *profiler, void *method, void *context) { line("ENTER", method); }
static void __cdecl left(void *profiler, void *method, void *context) { line("LEAVE", method); }
static void __cdecl exception_left(void *profiler, void *method, void *exception) { line("EXCEPTION-LEAVE", method); }
static DWORD WINAPI monitor(void *unused) {
    output = CreateFileW(L"C:\\airmai-mono-diagnostic.log", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                         NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD written;
    const char start[] = "AIRMAIDX_MONO_DIAGNOSTIC_LOADER_V3\r\n";
    if (output != INVALID_HANDLE_VALUE) WriteFile(output, start, sizeof(start)-1, &written, NULL);
    HMODULE mono = NULL;
    for (unsigned i=0; i<600 && !mono; ++i) {
        mono = GetModuleHandleW(L"mono-2.0-bdwgc.dll");
        if (!mono) Sleep(100);
    }
    if (!mono) return 1;
    void *(__cdecl *create)(void *) = (void *)GetProcAddress(mono, "mono_profiler_create");
    void (__cdecl *set_begin)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_jit_begin_callback");
    void (__cdecl *set_done)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_jit_done_callback");
    method_name = (void *)GetProcAddress(mono, "mono_method_full_name");
    mono_release = (void *)GetProcAddress(mono, "mono_free");
    if (!create || !set_begin || !set_done || !method_name || !mono_release) return 2;
    static LONG context;
    void *handle = create(&context);
    if (!handle) return 3;
    set_begin(handle, jit_begin); set_done(handle, jit_done);
    void (__cdecl *set_filter)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_call_instrumentation_filter_callback");
    void (__cdecl *set_enter)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_method_enter_callback");
    void (__cdecl *set_leave)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_method_leave_callback");
    void (__cdecl *set_exception)(void *, void *) = (void *)GetProcAddress(mono, "mono_profiler_set_method_exception_leave_callback");
    if (set_filter && set_enter && set_leave && set_exception) {
        set_enter(handle, entered); set_leave(handle, left); set_exception(handle, exception_left);
        set_filter(handle, call_filter);
    }
    const char ready[] = "MONO_PROFILER_READY\r\n";
    if (output != INVALID_HANDLE_VALUE) {
        WriteFile(output, ready, sizeof(ready)-1, &written, NULL); FlushFileBuffers(output);
    }
    // No asynchronous Mono stack dumps: Unity 2018's cooperative GC asserts
    // when its all-thread dumper walks these emulated/native transitions.
    return 0;
}
BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, void *reserved) {
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(module);
        HANDLE thread = CreateThread(NULL, 0, monitor, NULL, 0, NULL);
        if (thread) CloseHandle(thread);
    }
    return TRUE;
}
