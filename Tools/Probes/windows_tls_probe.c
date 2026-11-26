#include <windows.h>
#include <tlhelp32.h>

static LPTHREAD_START_ROUTINE original_startup;

static void marker(const wchar_t *path) {
    HANDLE file = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ, NULL,
        CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD pid = GetCurrentProcessId(), written = 0;
    WriteFile(file, &pid, sizeof(pid), &written, NULL);
    FlushFileBuffers(file);
    CloseHandle(file);
}

static void NTAPI tls_callback(void *module, DWORD reason, void *reserved) {
    (void)module; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) marker(L"C:\\airmai-remote-tls.bin");
}

__attribute__((section(".CRT$XLB"), used))
PIMAGE_TLS_CALLBACK airmai_tls_callback = tls_callback;

static DWORD WINAPI hooked_startup(void *argument) {
    marker(L"C:\\airmai-remote-startup.bin");
    return original_startup(argument);
}

static BOOL hook_suspended_startup(void) {
    HMODULE module = GetModuleHandleW(NULL);
    IMAGE_DOS_HEADER *dos = (IMAGE_DOS_HEADER *)module;
    IMAGE_NT_HEADERS *nt = (IMAGE_NT_HEADERS *)((char *)module + dos->e_lfanew);
    ULONG_PTR entry = (ULONG_PTR)module + nt->OptionalHeader.AddressOfEntryPoint;
    ULONG_PTR thread_start = (ULONG_PTR)GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlUserThreadStart");
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return FALSE;
    THREADENTRY32 thread = { .dwSize = sizeof(thread) };
    BOOL ok = FALSE;
    for (BOOL more = Thread32First(snapshot, &thread); more; more = Thread32Next(snapshot, &thread)) {
        if (thread.th32OwnerProcessID != GetCurrentProcessId() || thread.th32ThreadID == GetCurrentThreadId()) continue;
        HANDLE handle = OpenThread(THREAD_GET_CONTEXT | THREAD_SET_CONTEXT, FALSE, thread.th32ThreadID);
        if (!handle) continue;
        CONTEXT context = { .ContextFlags = CONTEXT_FULL };
        if (GetThreadContext(handle, &context) && context.Rip == thread_start && context.Rcx == entry) {
            original_startup = (LPTHREAD_START_ROUTINE)entry;
            context.Rcx = (ULONG_PTR)hooked_startup;
            ok = SetThreadContext(handle, &context);
        }
        CloseHandle(handle);
        if (ok) break;
    }
    CloseHandle(snapshot);
    return ok;
}

BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, LPVOID reserved) {
    (void)module; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        marker(L"C:\\airmai-remote-dll.bin");
        return hook_suspended_startup();
    }
    return TRUE;
}
