#include "win32_api.h"
#include "../script_platform.h"
#include <wchar.h>

static bool inAppContainer(void) {
    HANDLE token = NULL;
    DWORD isolated = 0, length = 0;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
    const bool valid = GetTokenInformation(token, TokenIsAppContainer, &isolated,
        sizeof(isolated), &length) && isolated != 0;
    CloseHandle(token);
    return valid;
}

void *platform_jsc_symbol(const char *name) {
    static HMODULE library;
    if (!library) {
        WCHAR path[32768];
        const DWORD length = GetModuleFileNameW(NULL, path, (DWORD)(sizeof(path) / sizeof(path[0])));
        if (!length || length >= sizeof(path) / sizeof(path[0])) return NULL;
        WCHAR *last = wcsrchr(path, L'\\');
        if (!last) return NULL;
        const WCHAR file[] = L"JavaScriptCore.dll";
        if ((size_t)(last + 1 - path) + sizeof(file) / sizeof(file[0]) > sizeof(path) / sizeof(path[0]))
            return NULL;
        memcpy(last + 1, file, sizeof(file));
        library = LoadLibraryExW(path, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    }
    return library ? (void *)GetProcAddress(library, name) : NULL;
}

uint64_t platform_script_monotonic_ns(void) {
    LARGE_INTEGER counter, frequency;
    QueryPerformanceCounter(&counter);
    QueryPerformanceFrequency(&frequency);
    const uint64_t ticks = (uint64_t)counter.QuadPart;
    const uint64_t per_second = (uint64_t)frequency.QuadPart;
    const uint64_t seconds = ticks / per_second;
    const double partial = (double)(ticks % per_second) / (double)per_second;
    return seconds * UINT64_C(1000000000) + (uint64_t)(partial * 1000000000.0);
}

static bool transfer(HANDLE handle, void *buffer, DWORD length, bool write) {
    uint8_t *cursor = buffer;
    while (length) {
        DWORD count = 0;
        const BOOL ok = write ? WriteFile(handle, cursor, length, &count, NULL)
                              : ReadFile(handle, cursor, length, &count, NULL);
        if (!ok || !count) return false;
        cursor += count;
        length -= count;
    }
    return true;
}

int platform_script_worker_run(void) {
    if (!inAppContainer()) return 1;
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!input || !output || input == INVALID_HANDLE_VALUE || output == INVALID_HANDLE_VALUE) return 1;
    StardustScriptWorker *state = NULL;
    uint32_t command[3];
    uint8_t message[STARDUST_SCRIPT_LIMIT];
    while (transfer(input, command, sizeof(command), false)) {
        if (command[2] > stardust_script_request_limit(command[0])) break;
        uint8_t *payload = command[2] ? HeapAlloc(GetProcessHeap(), 0, command[2]) : NULL;
        if (command[2] && !payload) break;
        const bool received = transfer(input, payload, command[2], false);
        uint32_t length = received ? (uint32_t)script_worker_handle(&state, command[0], command[1], payload, command[2], message, sizeof(message)) : 0;
        if (payload) HeapFree(GetProcessHeap(), 0, payload);
        if (!received) break;
        if (!transfer(output, &length, sizeof(length), true) ||
            !transfer(output, message, length, true)) break;
    }
    script_worker_close(&state);
    return 0;
}
