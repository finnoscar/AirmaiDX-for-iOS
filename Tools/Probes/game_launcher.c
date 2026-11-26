#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <tlhelp32.h>
static WCHAR command[4096], work[32768];
static HANDLE log_file = INVALID_HANDLE_VALUE;
static HANDLE actual_daemon;
static HANDLE game_output, game_input;
static void inject_diagnostic(HANDLE game) {
    const WCHAR path[] = L"C:\\AirmaiMonoDiagnostic.dll";
    void *remote = VirtualAllocEx(game, NULL, sizeof(path), MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    SIZE_T written;
    HANDLE thread = NULL;
    if (remote && WriteProcessMemory(game, remote, path, sizeof(path), &written) && written == sizeof(path))
        thread = CreateRemoteThread(game, NULL, 0, (LPTHREAD_START_ROUTINE)LoadLibraryW, remote, 0, NULL);
    if (thread) {
        // Keep the argument alive even on timeout: the target may still use it.
        if (WaitForSingleObject(thread, 20000) == WAIT_OBJECT_0)
            VirtualFreeEx(game, remote, 0, MEM_RELEASE);
        CloseHandle(thread);
    } else if (remote) VirtualFreeEx(game, remote, 0, MEM_RELEASE);
}
static void stop_daemon(void) {
    if (!actual_daemon) return;
    if (WaitForSingleObject(actual_daemon, 0) == WAIT_TIMEOUT) TerminateProcess(actual_daemon, 0);
    CloseHandle(actual_daemon); actual_daemon = NULL;
}
static void report(const char *text) {
    DWORD n = 0, written; while (text[n]) ++n;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text, n, &written, 0);
    if (log_file != INVALID_HANDLE_VALUE) { WriteFile(log_file, text, n, &written, 0); FlushFileBuffers(log_file); }
}
static void failure(const char *step, DWORD error) {
    char digits[16]; unsigned n = 0;
    report(step); report(" error=");
    do { digits[n++] = (char)('0' + error % 10); error /= 10; } while (error);
    while (n) { char one[2] = {digits[--n], 0}; report(one); }
    report("\r\n");
}
static HANDLE find_daemon(DWORD injector) {
    HANDLE snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return NULL;
    static PROCESSENTRY32W item; item.dwSize = sizeof(item);
    HANDLE result = NULL;
    if (Process32FirstW(snapshot, &item)) do {
        if (item.th32ParentProcessID == injector && !lstrcmpiW(item.szExeFile, L"amdaemon.exe")) {
            result = OpenProcess(SYNCHRONIZE | PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, item.th32ProcessID);
            break;
        }
    } while (Process32NextW(snapshot, &item));
    CloseHandle(snapshot);
    return result;
}
void WinMainCRTStartup(void) {
    log_file = CreateFileW(L"C:\\airmai-game-launcher.log", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           0, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
    report("AIRMAIDX_IOS_GAME_LAUNCHER_V1\r\n");
    if (!GetEnvironmentVariableW(L"AIRMAIDX_WORKDIR", work, 32768) || !SetCurrentDirectoryW(work)) {
        failure("workdir", GetLastError()); ExitProcess(2);
    }
    // Normal DLL injection; -d attaches a Windows debugger and is not needed
    // for launching. Keep the real daemon handle for cleanup after inject exits.
    const WCHAR *inject = L"inject.exe -k mai2hook.dll amdaemon.exe -f -c config_common.json config_server.json config_client.json";
    unsigned i = 0; do { command[i] = inject[i]; } while (inject[i++]);
    // Some matching daemon builds ship this fourth config. Preserve its
    // position after the shared defaults, as in those packages' start scripts.
    if (GetFileAttributesW(L"config_hook.json") != INVALID_FILE_ATTRIBUTES) {
        const WCHAR extra[] = L" config_hook.json";
        --i;
        for (unsigned j = 0; (command[i++] = extra[j]) != 0; ++j) {}
        report("AMDAEMON_CONFIG_HOOK_INCLUDED\r\n");
    }
    STARTUPINFOW startup = {0}; PROCESS_INFORMATION daemon = {0}, game = {0};
    startup.cb = sizeof(startup);
    // A headless iOS Wine parent has no console. Supply valid inherited
    // streams so Mono's native assertions/abort reason are actually retained.
    SECURITY_ATTRIBUTES streams = {sizeof(streams), NULL, TRUE};
    game_output = CreateFileW(L"C:\\airmai-game-output.log", GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE, &streams, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    game_input = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
        &streams, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (game_output == INVALID_HANDLE_VALUE || game_input == INVALID_HANDLE_VALUE) {
        failure("game-streams", GetLastError()); ExitProcess(6);
    }
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = game_input;
    startup.hStdOutput = startup.hStdError = game_output;
    report("AMDAEMON_CREATE_BEGIN\r\n");
    if (!CreateProcessW(L"inject.exe", command, 0, 0, TRUE, 0, 0, work, &startup, &daemon)) {
        failure("inject", GetLastError()); ExitProcess(3);
    }
    DWORD inject_wait = WaitForSingleObject(daemon.hProcess, 20000);
    DWORD inject_status = 0; GetExitCodeProcess(daemon.hProcess, &inject_status);
    actual_daemon = find_daemon(daemon.dwProcessId);
    if (inject_wait != WAIT_OBJECT_0 || inject_status || !actual_daemon) {
        failure("inject-exit", inject_wait != WAIT_OBJECT_0 ? ERROR_TIMEOUT : inject_status ? inject_status : ERROR_NOT_FOUND);
        stop_daemon();
        if (inject_wait == WAIT_TIMEOUT) TerminateProcess(daemon.hProcess, 3);
        ExitProcess(3);
    }
    report("AMDAEMON_INJECTED\r\n");
    if (!GetEnvironmentVariableW(L"AIRMAIDX_GAME_COMMAND", command, 4096)) {
        failure("game-command", GetLastError()); stop_daemon(); ExitProcess(4);
    }
    report("SINMAI_CREATE_BEGIN\r\n");
    WCHAR diagnostic_flag[8];
    BOOL diagnostic = GetEnvironmentVariableW(L"AIRMAI_MONO_DIAGNOSTIC", diagnostic_flag, 8) && diagnostic_flag[0] == '1';
    if (!CreateProcessW(L"Sinmai.exe", command, 0, 0, TRUE, diagnostic ? CREATE_SUSPENDED : 0, 0, work, &startup, &game)) {
        failure("game", GetLastError()); stop_daemon(); ExitProcess(5);
    }
    report("SINMAI_PROCESS_CREATED\r\n");
    if (diagnostic) {
        inject_diagnostic(game.hProcess);
        ResumeThread(game.hThread);
        report("MONO_DIAGNOSTIC_REQUESTED\r\n");
    }
    // Observe an independent daemon exit without changing the lifetime of Sinmai.
    HANDLE processes[] = {game.hProcess, actual_daemon};
    DWORD wait_result = WaitForMultipleObjects(2, processes, FALSE, INFINITE);
    if (WaitForSingleObject(actual_daemon, 0) == WAIT_OBJECT_0) {
        DWORD daemon_status;
        if (GetExitCodeProcess(actual_daemon, &daemon_status)) failure("AMDAEMON_EXIT", daemon_status);
    }
    if (wait_result != WAIT_OBJECT_0) WaitForSingleObject(game.hProcess, INFINITE);
    DWORD status = 0; GetExitCodeProcess(game.hProcess, &status);
    failure("SINMAI_EXIT", status);
    // The daemon and game share the app's Wine session; stop the daemon when
    // the game ends rather than leaving an invisible process running.
    stop_daemon();
    CloseHandle(game.hThread); CloseHandle(game.hProcess);
    CloseHandle(daemon.hThread); CloseHandle(daemon.hProcess);
    CloseHandle(game_output); CloseHandle(game_input);
    if (log_file != INVALID_HANDLE_VALUE) CloseHandle(log_file);
    ExitProcess(status);
}
