#include <windows.h>
#include <wchar.h>
#include <string.h>

static BOOL write_marker(const wchar_t *path, const char *text, DWORD size) {
    HANDLE file = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS,
        FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return FALSE;
    DWORD written = 0;
    BOOL ok = WriteFile(file, text, size, &written, NULL);
    FlushFileBuffers(file);
    CloseHandle(file);
    return ok && written == size;
}

static BOOL check_pid_marker(const wchar_t *path, DWORD expected) {
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (file == INVALID_HANDLE_VALUE) return FALSE;
    DWORD pid = 0, read = 0;
    BOOL ok = ReadFile(file, &pid, sizeof(pid), &read, NULL);
    CloseHandle(file);
    return ok && read == sizeof(pid) && pid == expected;
}

static BOOL check_debug_attach(DWORD pid) {
    if (!DebugActiveProcess(pid)) return FALSE;
    BOOL seen_breakpoint = FALSE, ok = TRUE;
    ULONGLONG deadline = GetTickCount64() + 10000;
    while (GetTickCount64() < deadline && !seen_breakpoint) {
        DEBUG_EVENT event = {0};
        if (!WaitForDebugEvent(&event, 500)) continue;
        if (event.dwDebugEventCode == CREATE_PROCESS_DEBUG_EVENT && event.u.CreateProcessInfo.hFile)
            CloseHandle(event.u.CreateProcessInfo.hFile);
        if (event.dwDebugEventCode == LOAD_DLL_DEBUG_EVENT && event.u.LoadDll.hFile)
            CloseHandle(event.u.LoadDll.hFile);
        if (event.dwDebugEventCode == EXCEPTION_DEBUG_EVENT)
            seen_breakpoint = event.u.Exception.ExceptionRecord.ExceptionCode == EXCEPTION_BREAKPOINT;
        if (!ContinueDebugEvent(event.dwProcessId, event.dwThreadId, DBG_CONTINUE)) { ok = FALSE; break; }
    }
    BOOL detached = DebugActiveProcessStop(pid);
    return ok && seen_breakpoint && detached;
}

#if defined(__x86_64__)
static BOOL check_guest_jit(void) {
    unsigned char *code = VirtualAlloc(NULL, 0x100000, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    if (!code) return FALSE;
    BOOL ok = TRUE;
    for (unsigned iteration = 0; iteration < 64; ++iteration) {
        // Rewrite a translated page, then execute it again. A stale FEX
        // translation or a write-untrap that leaves host RX must fail here.
        unsigned char bytes[32];
        memset(bytes, 0x90, sizeof(bytes));
        bytes[0] = 0xb8; // mov eax,imm32; ret
        unsigned expected = 1000 + iteration;
        memcpy(bytes + 1, &expected, sizeof(expected));
        bytes[5] = 0xc3;
        memcpy(code, bytes, sizeof(bytes));
        FlushInstructionCache(GetCurrentProcess(), code, sizeof(bytes));
        if (((unsigned (*)(void))code)() != expected) { ok = FALSE; break; }
    }
    VirtualFree(code, 0, MEM_RELEASE);
    const char marker[] = "AIRMAIDX_GUEST_JIT_PASS:64";
    return ok && write_marker(L"C:\\airmai-guest-jit-success.txt", marker, sizeof(marker) - 1);
}
#endif

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "memory")) {
        const char text[] = "AIRMAIDX_CHILD_EXECUTED\r\n";
        return write_marker(L"C:\\airmai-child-success.txt", text, sizeof(text) - 1) ? 23 : 120;
    }
    DeleteFileW(L"C:\\airmai-child-success.txt");
    wchar_t module[1024], command[1100];
    if (!GetModuleFileNameW(NULL, module, 1024)) return 121;
    if (swprintf(command, 1100, L"\"%ls\" child", module) < 0) return 122;
    STARTUPINFOW startup = {0};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION process = {0};
    BOOL memory_test = argc > 1 && !strcmp(argv[1], "memory");
#if defined(__x86_64__)
    if (memory_test && !check_guest_jit()) return 146;
#endif
    if (!CreateProcessW(module, command, NULL, NULL, FALSE, memory_test ? CREATE_SUSPENDED : 0, NULL, L"C:\\", &startup, &process)) return 123;
    if (memory_test) {
        // Windows debugger attachment is a separate diagnostic experiment;
        // normal injection/launch does not require it.
        if (argc > 2 && !strcmp(argv[2], "debug") && !check_debug_attach(process.dwProcessId)) {
            TerminateProcess(process.hProcess, 147);
            CloseHandle(process.hThread); CloseHandle(process.hProcess);
            return 147;
        }
        const char payload[] = "AIRMAIDX_REMOTE_MEMORY";
        char readback[sizeof(payload)] = {0};
        SIZE_T written = 0, read = 0;
        void *remote = VirtualAllocEx(process.hProcess, NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        DWORD failure = 0;
        if (!remote) failure = 130;
        else if (!WriteProcessMemory(process.hProcess, remote, payload, sizeof(payload), &written) || written != sizeof(payload)) failure = 131;
        else if (!ReadProcessMemory(process.hProcess, remote, readback, sizeof(readback), &read) || read != sizeof(payload) || memcmp(payload, readback, sizeof(payload))) failure = 132;
        DWORD old = 0;
        if (!failure && !VirtualProtectEx(process.hProcess, remote, 4096, PAGE_EXECUTE_READ, &old)) failure = 133;
        const char changed[] = "AIRMAIDX_RX_WRITE_PASS";
        if (!failure && (!WriteProcessMemory(process.hProcess, remote, changed, sizeof(changed), &written) || written != sizeof(changed))) failure = 134;
        if (!failure && (!ReadProcessMemory(process.hProcess, remote, readback, sizeof(changed), &read) || read != sizeof(changed) || memcmp(changed, readback, sizeof(changed)))) failure = 136;
        // Execute a self-authored guest function in a remote thread while
        // the child's primary thread remains CREATE_SUSPENDED.
        const unsigned char code[] = {0xb8, 0x2a, 0, 0, 0, 0xc3}; // x64: mov eax,42; ret
        if (!failure && !WriteProcessMemory(process.hProcess, remote, code, sizeof(code), &written)) failure = 137;
        HANDLE remote_thread = NULL;
        if (!failure) {
            remote_thread = CreateRemoteThread(process.hProcess, NULL, 0, (LPTHREAD_START_ROUTINE)remote, NULL, 0, NULL);
            DWORD remote_exit = 0;
            if (!remote_thread) failure = 138;
            else if (WaitForSingleObject(remote_thread, 10000) != WAIT_OBJECT_0 || !GetExitCodeThread(remote_thread, &remote_exit) || remote_exit != 42) failure = 139;
        }
        if (remote_thread) CloseHandle(remote_thread);
        // Use the parent's system API address just as a Windows injector does.
        // Both TLS and DllMain must execute in the still-suspended child.
        DeleteFileW(L"C:\\airmai-remote-tls.bin");
        DeleteFileW(L"C:\\airmai-remote-dll.bin");
        DeleteFileW(L"C:\\airmai-remote-startup.bin");
        const char dll[] = "C:\\windows-tls-x86_64.dll";
        if (!failure && !WriteProcessMemory(process.hProcess, remote, dll, sizeof(dll), &written)) failure = 140;
        remote_thread = NULL;
        if (!failure) {
            LPTHREAD_START_ROUTINE load = (LPTHREAD_START_ROUTINE)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "LoadLibraryA");
            remote_thread = CreateRemoteThread(process.hProcess, NULL, 0, load, remote, 0, NULL);
            DWORD result = 0;
            if (!remote_thread) failure = 141;
            else if (WaitForSingleObject(remote_thread, 20000) != WAIT_OBJECT_0 || !GetExitCodeThread(remote_thread, &result) || !result) failure = 142;
            else if (!check_pid_marker(L"C:\\airmai-remote-tls.bin", process.dwProcessId)) failure = 143;
            else if (!check_pid_marker(L"C:\\airmai-remote-dll.bin", process.dwProcessId)) failure = 144;
        }
        if (remote_thread) CloseHandle(remote_thread);
        if (remote) VirtualFreeEx(process.hProcess, remote, 0, MEM_RELEASE);
        if (!failure && ResumeThread(process.hThread) == (DWORD)-1) failure = 135;
        if (failure) {
            TerminateProcess(process.hProcess, failure);
            CloseHandle(process.hThread);
            CloseHandle(process.hProcess);
            return (int)failure;
        }
    }
    DWORD wait = WaitForSingleObject(process.hProcess, 30000), exit = 0;
    BOOL ok = GetExitCodeProcess(process.hProcess, &exit);
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    if (wait != WAIT_OBJECT_0 || !ok || exit != 23) return 124;
    if (GetFileAttributesW(L"C:\\airmai-child-success.txt") == INVALID_FILE_ATTRIBUTES) return 125;
    if (memory_test && !check_pid_marker(L"C:\\airmai-remote-startup.bin", process.dwProcessId)) return 145;
    const char text[] = "AIRMAIDX_CHAIN_PROBE_PASS\r\n";
    return write_marker(L"C:\\airmai-chain-success.txt", text, sizeof(text) - 1) ? 42 : 126;
}
