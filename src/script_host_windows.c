#include "win32_api.h"
#include <aclapi.h>
#include <userenv.h>
#include <wchar.h>
#include "script_platform.h"

#define RESPONSE (WM_APP + 61)
#define ARRAY_LEN(a) (sizeof(a) / sizeof((a)[0]))

typedef struct {
    volatile LONG references;
    uint64_t generation;
    HANDLE job;
    HANDLE send;
    HANDLE receive;
} Session;

typedef struct {
    Session *session;
    uint64_t identifier;
    uint32_t command[3];
    uint32_t length;
    uint8_t snapshot[STARDUST_SCRIPT_LIMIT];
    uint8_t payload[];
} Operation;

static HWND dispatcher;
static Session *session;
static uint64_t pending;
static UINT_PTR deadline;
static UINT_PTR scriptTimer;
static uint64_t scriptToken;
static UINT_PTR nextTimer;

static UINT_PTR startTimer(UINT delay_ms) {
    // Never recycle an ID across a cancellation and a newly scheduled callback.
    if (!++nextTimer) ++nextTimer;
    return SetTimer(dispatcher, nextTimer, delay_ms, NULL);
}

static void clearScriptTimer(void) {
    if (scriptTimer) KillTimer(dispatcher, scriptTimer);
    scriptTimer = 0;
    scriptToken = 0;
}

bool platform_script_schedule(uint64_t generation, uint64_t token, uint32_t delay_ms) {
    if (!session || generation != session->generation) return false;
    clearScriptTimer();
    if (!token) return true;

    scriptTimer = startTimer(delay_ms);
    if (!scriptTimer) return false;
    scriptToken = token;
    return true;
}

static void releaseSession(Session *entry) {
    if (InterlockedDecrement(&entry->references) != 0) return;
    if (entry->send) CloseHandle(entry->send);
    if (entry->receive) CloseHandle(entry->receive);
    if (entry->job) CloseHandle(entry->job);
    HeapFree(GetProcessHeap(), 0, entry);
}

void platform_script_cancel(void) {
    clearScriptTimer();
    if (deadline) KillTimer(dispatcher, deadline);
    deadline = 0;
    pending = 0;
    if (session) {
        Session *old = session;
        session = NULL;
        if (old->job) TerminateJobObject(old->job, 124);
        releaseSession(old);
    }
}

static bool allowWorkerRead(WCHAR *path, PSID sid) {
    PACL existing = NULL, updated = NULL;
    PSECURITY_DESCRIPTOR security = NULL;
    if (GetNamedSecurityInfoW(path, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, &existing, NULL, &security)
            != ERROR_SUCCESS) return false;
    EXPLICIT_ACCESS_W access = {0};
    access.grfAccessPermissions = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE;
    access.grfAccessMode = GRANT_ACCESS;
    access.grfInheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT;
    BuildTrusteeWithSidW(&access.Trustee, sid);
    DWORD status = SetEntriesInAclW(1, &access, existing, &updated);
    if (status == ERROR_SUCCESS)
        status = SetNamedSecurityInfoW(path, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, updated, NULL);
    if (updated) LocalFree(updated);
    LocalFree(security);
    return status == ERROR_SUCCESS;
}

static bool launchWorker(Session *entry) {
    const WCHAR profile[] = L"org.stardustbrowser.Stardust.Script";
    const WCHAR folder[] = L"script-worker";
    const WCHAR worker[] = L"\\StardustScript.exe";
    WCHAR path[32768], command[32771], directory[32768];
    DWORD length = GetModuleFileNameW(NULL, directory, ARRAY_LEN(directory));
    if (!length || length >= ARRAY_LEN(directory)) return false;
    WCHAR *last = wcsrchr(directory, L'\\');
    if (!last || (size_t)(last + 1 - directory) + ARRAY_LEN(folder) + ARRAY_LEN(worker) > ARRAY_LEN(path)) return false;
    memcpy(last + 1, folder, sizeof(folder));
    const size_t directory_length = wcslen(directory);
    memcpy(path, directory, directory_length * sizeof(WCHAR));
    memcpy(path + directory_length, worker, sizeof(worker));
    const size_t path_length = wcslen(path);
    command[0] = L'"';
    memcpy(command + 1, path, path_length * sizeof(WCHAR));
    command[path_length + 1] = L'"';
    command[path_length + 2] = 0;

    /* The child receives no inherited user environment or credentials. */
    WCHAR environment[MAX_PATH + 16] = L"SystemRoot=";
    DWORD root = GetWindowsDirectoryW(environment + 11, ARRAY_LEN(environment) - 12);
    if (!root || root >= ARRAY_LEN(environment) - 12) return false;
    environment[11 + root + 1] = 0;

    PSID sid = NULL;
    HRESULT found = CreateAppContainerProfile(profile, L"Stardust Script", L"Sandbox for the bundled JavaScript demo", NULL, 0, &sid);
    if (found == HRESULT_FROM_WIN32(ERROR_ALREADY_EXISTS))
        found = DeriveAppContainerSidFromAppContainerName(profile, &sid);
    if (FAILED(found) || !sid) return false;

    HANDLE childInput = NULL, childOutput = NULL;
    LPPROC_THREAD_ATTRIBUTE_LIST attributes = NULL;
    bool initialized = false, running = false;
    PROCESS_INFORMATION process = {0};
    STARTUPINFOEXW startup = {0};
    SECURITY_CAPABILITIES capabilities = {0};
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    SIZE_T size = 0;

    if (!allowWorkerRead(directory, sid)) goto done;
    if (!CreatePipe(&childInput, &entry->send, &inherit, 0) ||
        !CreatePipe(&entry->receive, &childOutput, &inherit, 0)) goto done;
    if (!SetHandleInformation(entry->send, HANDLE_FLAG_INHERIT, 0) ||
        !SetHandleInformation(entry->receive, HANDLE_FLAG_INHERIT, 0)) goto done;

    InitializeProcThreadAttributeList(NULL, 2, 0, &size);
    attributes = HeapAlloc(GetProcessHeap(), 0, size);
    if (!attributes || !InitializeProcThreadAttributeList(attributes, 2, 0, &size)) goto done;
    initialized = true;
    capabilities.AppContainerSid = sid;
    HANDLE handles[] = { childInput, childOutput };
    if (!UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES,
            &capabilities, sizeof(capabilities), NULL, NULL) ||
        !UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            handles, sizeof(handles), NULL, NULL)) goto done;

    entry->job = CreateJobObjectW(NULL, NULL);
    if (!entry->job) goto done;
    limits.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_PROCESS_MEMORY;
    limits.BasicLimitInformation.ActiveProcessLimit = 1;
    limits.ProcessMemoryLimit = 384u * 1024u * 1024u;
    if (!SetInformationJobObject(entry->job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) goto done;

    startup.StartupInfo.cb = sizeof(startup);
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = childInput;
    startup.StartupInfo.hStdOutput = childOutput;
    startup.StartupInfo.hStdError = childOutput;
    startup.lpAttributeList = attributes;
    if (!CreateProcessW(path, command, NULL, NULL, TRUE,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
            environment, directory, &startup.StartupInfo, &process)) goto done;
    if (!AssignProcessToJobObject(entry->job, process.hProcess)) goto done;
    if (ResumeThread(process.hThread) == (DWORD)-1) goto done;
    running = true;

done:
    if (process.hProcess) {
        if (!running) TerminateProcess(process.hProcess, 1);
        CloseHandle(process.hProcess);
    }
    if (process.hThread) CloseHandle(process.hThread);
    if (childInput) CloseHandle(childInput);
    if (childOutput) CloseHandle(childOutput);
    if (initialized) DeleteProcThreadAttributeList(attributes);
    if (attributes) HeapFree(GetProcessHeap(), 0, attributes);
    FreeSid(sid);
    return running;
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

static DWORD WINAPI roundTrip(void *argument) {
    Operation *request = argument;
    Session *entry = request->session;
    if (!transfer(entry->send, request->command, sizeof(request->command), true) ||
        !transfer(entry->send, request->payload, request->command[2], true) ||
        !transfer(entry->receive, &request->length, sizeof(request->length), false) ||
        request->length > sizeof(request->snapshot) ||
        !transfer(entry->receive, request->snapshot, request->length, false)) request->length = 0;
    if (!PostMessageW(dispatcher, RESPONSE, 0, (LPARAM)request)) {
        releaseSession(entry);
        HeapFree(GetProcessHeap(), 0, request);
    }
    return 0;
}

static LRESULT CALLBACK scriptMessage(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == RESPONSE) {
        Operation *operation = (Operation *)lparam;
        Session *entry = operation->session;
        if (session == entry && pending == operation->identifier) {
            KillTimer(dispatcher, deadline);
            deadline = 0;
            pending = 0;
            const char *problem = operation->length ? NULL : "The sandboxed JavaScript worker stopped.";
            if (problem) platform_script_cancel();
            browser_script_reply(entry->generation, operation->identifier, operation->snapshot,
                                 operation->length, problem);
        }
        releaseSession(entry);
        HeapFree(GetProcessHeap(), 0, operation);
        return 0;
    }
    if (message == WM_TIMER && wparam != 0 && wparam == deadline) {
        if (session && pending) {
            const uint64_t generation = session->generation, identifier = pending;
            platform_script_cancel();
            browser_script_reply(generation, identifier, NULL, 0, "The sandboxed JavaScript worker timed out.");
        }
        return 0;
    }
    if (message == WM_TIMER && wparam != 0 && wparam == scriptTimer) {
        const uint64_t generation = session->generation, token = scriptToken;
        clearScriptTimer();
        browser_script_timer(generation, token);
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

bool platform_script_send(uint64_t generation, uint64_t request, uint32_t command, uint32_t node, const uint8_t *payload, size_t length) {
    if (length > stardust_script_request_limit(command) || (length && !payload)) return false;
    if (session && session->generation != generation) platform_script_cancel();
    if (pending) return false;
    if (!dispatcher) {
        WNDCLASSW windowClass = {0};
        windowClass.lpfnWndProc = scriptMessage;
        windowClass.lpszClassName = L"StardustScriptMessages";
        windowClass.hInstance = GetModuleHandleW(NULL);
        if (!RegisterClassW(&windowClass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
        dispatcher = CreateWindowExW(0, windowClass.lpszClassName, NULL, 0, 0, 0, 0, 0,
                                   HWND_MESSAGE, NULL, windowClass.hInstance, NULL);
        if (!dispatcher) return false;
    }
    if (!session) {
        session = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*session));
        if (!session) return false;
        session->references = 1;
        session->generation = generation;
        if (!launchWorker(session)) {
            platform_script_cancel();
            return false;
        }
    }
    Operation *operation = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*operation) + length);
    if (!operation) return false;
    deadline = startTimer((command == 1 || command == 5) ? STARDUST_SCRIPT_STARTUP_MS : STARDUST_SCRIPT_TIMEOUT_MS);
    if (!deadline) {
        HeapFree(GetProcessHeap(), 0, operation);
        return false;
    }
    operation->session = session;
    operation->identifier = request;
    operation->command[0] = command;
    operation->command[1] = node;
    operation->command[2] = (uint32_t)length;
    if (length) memcpy(operation->payload, payload, length);
    pending = request;
    InterlockedIncrement(&session->references);
    HANDLE thread = CreateThread(NULL, 0, roundTrip, operation, 0, NULL);
    if (!thread) {
        releaseSession(session);
        HeapFree(GetProcessHeap(), 0, operation);
        platform_script_cancel();
        return false;
    }
    CloseHandle(thread);
    return true;
}

void platform_script_pump(void) {
    MSG message;
    if (dispatcher && PeekMessageW(&message, dispatcher, 0, 0, PM_REMOVE))
        DispatchMessageW(&message);
    else
        Sleep(10);
}
