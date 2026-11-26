#include <windows.h>

// A self-authored PE canary. A disk marker distinguishes actual execution
// from Wine's thread merely starting or returning an uninitialized exit code.
int main(void) {
    const char marker[] = "AIRMAIDX_WINDOWS_PROBE_PASS\r\n";
    HANDLE file = CreateFileW(L"C:\\airmai-probe-success.txt", GENERIC_WRITE,
                             FILE_SHARE_READ, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return 101;
    DWORD written = 0;
    BOOL ok = WriteFile(file, marker, sizeof(marker) - 1, &written, NULL);
    FlushFileBuffers(file);
    CloseHandle(file);
    if (!ok || written != sizeof(marker) - 1) return 102;
    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    WriteFile(output, marker, sizeof(marker) - 1, &written, NULL);
    return 42;
}
