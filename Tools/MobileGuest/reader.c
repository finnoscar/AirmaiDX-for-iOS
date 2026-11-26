#include <windows.h>
#include <stdint.h>
#include <string.h>

#define ROOT L"C:\\AirmaiMobile\\"
static SRWLOCK guard = SRWLOCK_INIT;
static uint64_t idm, present_until, next_poll, next_health, aime_ticket;
static BOOL ready, aime_present;
static BYTE aime_code[10];

static uint64_t unix_ms(void) {
    FILETIME t; GetSystemTimeAsFileTime(&t);
    return (((uint64_t)t.dwHighDateTime << 32) | t.dwLowDateTime) / 10000 - 11644473600000ULL;
}

static void marker(const wchar_t *path) {
    HANDLE file = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_DELETE,
                              NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file != INVALID_HANDLE_VALUE) CloseHandle(file);
}

static uint64_t current_card_ticket(void) {
    HANDLE file = CreateFileW(ROOT L"card-page", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return 0;
    BYTE text[21]; DWORD count = 0;
    BOOL ok = ReadFile(file, text, sizeof(text), &count, NULL);
    CloseHandle(file);
    if (!ok || count == 0 || count > 19) return 0;
    uint64_t ticket = 0;
    for (DWORD i = 0; i < count; ++i) {
        if (text[i] < '0' || text[i] > '9') return 0;
        ticket = ticket * 10 + (text[i] - '0');
    }
    return ticket;
}

__declspec(dllexport) uint16_t aime_io_get_api_version(void) { return 0x0100; }
__declspec(dllexport) HRESULT aime_io_init(void) {
    marker(ROOT L"reader-initialized");
    return S_OK;
}
__declspec(dllexport) HRESULT aime_io_nfc_poll(uint8_t unit) {
    if (unit != 0) return S_FALSE;
    AcquireSRWLockExclusive(&guard);
    uint64_t tick = GetTickCount64();
    if (!ready || tick >= next_health) {
        marker(ROOT L"reader-ready"); ready = TRUE; next_health = tick + 1000;
    }
    if (tick >= next_poll) {
        next_poll = tick + 35;
        HANDLE file = CreateFileW(ROOT L"card", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE,
                                  NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (file != INVALID_HANDLE_VALUE) {
            BYTE packet[27]; DWORD count = 0;
            BOOL ok = ReadFile(file, packet, sizeof(packet), &count, NULL);
            CloseHandle(file);
            DeleteFileW(ROOT L"card");
            uint64_t deadline = 0, candidate = 0, ticket = 0;
            if (ok && (count == 16 || count == 24 || count == 26)) {
                for (int i = 0; i < 8; ++i) deadline |= (uint64_t)packet[i] << (8*i);
                uint64_t now = unix_ms();
                if (deadline > now && deadline - now <= 5000) {
                    BOOL valid = TRUE;
                    if (count == 16) {
                        for (int i = 8; i < 16; ++i) candidate = (candidate << 8) | packet[i];
                        valid = candidate != 0;
                    } else {
                        for (int i = 0; i < 8; ++i) ticket |= (uint64_t)packet[8+i] << (8*i);
                        valid = ticket > 0 && ticket == current_card_ticket();
                        if (count == 24) {
                            for (int i = 16; i < 24; ++i) candidate = (candidate << 8) | packet[i];
                            if (!candidate) valid = FALSE;
                        } else {
                            for (int i = 16; i < 26; ++i) {
                                if ((packet[i] >> 4) > 9 || (packet[i] & 15) > 9) valid = FALSE;
                            }
                        }
                    }
                    if (valid) {
                        idm = candidate;
                        aime_present = count == 26;
                        aime_ticket = ticket;
                        if (aime_present) memcpy(aime_code, packet + 16, sizeof(aime_code));
                        else SecureZeroMemory(aime_code, sizeof(aime_code));
                        present_until = tick + 1700;
                        DeleteFileW(ROOT L"reader-ack");
                    }
                }
            }
        }
    }
    if (tick >= present_until) {
        idm = 0;
        if (aime_present) SecureZeroMemory(aime_code, sizeof(aime_code));
        aime_present = FALSE;
    }
    ReleaseSRWLockExclusive(&guard);
    return S_OK;
}
__declspec(dllexport) HRESULT aime_io_nfc_get_felica_id(uint8_t unit, uint64_t *out) {
    if (unit || !out) return S_FALSE;
    AcquireSRWLockExclusive(&guard);
    HRESULT result = S_FALSE;
    if (idm && GetTickCount64() < present_until && (!aime_ticket || aime_ticket == current_card_ticket())) {
        *out = idm;
        if (GetFileAttributesW(ROOT L"reader-ack") == INVALID_FILE_ATTRIBUTES) marker(ROOT L"reader-ack");
        result = S_OK;
    }
    ReleaseSRWLockExclusive(&guard);
    return result;
}
__declspec(dllexport) HRESULT aime_io_nfc_get_aime_id(uint8_t unit, uint8_t *out, size_t size) {
    if (unit || !out || size < sizeof(aime_code)) return S_FALSE;
    AcquireSRWLockExclusive(&guard);
    HRESULT result = S_FALSE;
    if (aime_present && GetTickCount64() < present_until && aime_ticket == current_card_ticket()) {
        memcpy(out, aime_code, sizeof(aime_code));
        if (GetFileAttributesW(ROOT L"reader-ack") == INVALID_FILE_ATTRIBUTES) marker(ROOT L"reader-ack");
        result = S_OK;
    }
    ReleaseSRWLockExclusive(&guard);
    return result;
}
__declspec(dllexport) void aime_io_led_set_color(uint8_t unit, uint8_t r, uint8_t g, uint8_t b) {
    (void)unit; (void)r; (void)g; (void)b;
}
