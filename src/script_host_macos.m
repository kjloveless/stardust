#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#include "script_platform.h"

static xpc_connection_t scriptConnection;
static uint64_t scriptGeneration;
static uint64_t pendingScript;
static dispatch_source_t scriptTimer;
static uint64_t scriptTimerRevision;

static void clearScriptTimer(void) {
    ++scriptTimerRevision;
    if (scriptTimer) dispatch_source_cancel(scriptTimer);
    scriptTimer = nil;
}

bool platform_script_schedule(uint64_t generation, uint64_t token, uint32_t delay_ms) {
    if (!scriptConnection || generation != scriptGeneration) return false;
    clearScriptTimer();
    if (!token) return true;

    scriptTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!scriptTimer) return false;
    const uint64_t revision = scriptTimerRevision;
    dispatch_source_set_event_handler(scriptTimer, ^{
        if (scriptTimerRevision != revision || scriptGeneration != generation) return;
        clearScriptTimer();
        browser_script_timer(generation, token);
    });
    dispatch_source_set_timer(scriptTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay_ms * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(scriptTimer);
    return true;
}

void platform_script_cancel(void) {
    clearScriptTimer();
    pendingScript = 0;
    scriptGeneration = 0;
    if (scriptConnection) xpc_connection_cancel(scriptConnection);
    scriptConnection = nil;
}

bool platform_script_send(uint64_t generation, uint64_t request, uint32_t command, uint32_t node, const uint8_t *payload, size_t length) {
    if (length > stardust_script_request_limit(command) || (length && !payload)) return false;
    if (generation != scriptGeneration) platform_script_cancel();
    if (pendingScript != 0) return false;
    if (!scriptConnection) {
        scriptConnection = xpc_connection_create(STARDUST_SCRIPT_SERVICE, dispatch_get_main_queue());
        if (!scriptConnection) return false;
        xpc_connection_set_event_handler(scriptConnection, ^(xpc_object_t event) { (void)event; });
        xpc_connection_resume(scriptConnection);
        scriptGeneration = generation;
    }

    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(message, "command", command);
    xpc_dictionary_set_uint64(message, "node", node);
    if (length) xpc_dictionary_set_data(message, "payload", payload, length);
    pendingScript = request;
    xpc_connection_t connection = scriptConnection;

    xpc_connection_send_message_with_reply(connection, message, dispatch_get_main_queue(), ^(xpc_object_t reply) {
        if (scriptConnection != connection || generation != scriptGeneration || request != pendingScript) return;
        pendingScript = 0;
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
            const char *description = xpc_get_type(reply) == XPC_TYPE_ERROR
                ? xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION) : NULL;
            platform_script_cancel();
            browser_script_reply(generation, request, NULL, 0,
                description ?: "The sandboxed JavaScript worker stopped.");
            return;
        }
        size_t size = 0;
        const void *bytes = xpc_dictionary_get_data(reply, "snapshot", &size);
        const char *problem = xpc_dictionary_get_string(reply, "problem");
        browser_script_reply(generation, request, bytes, size, problem);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ((command == 1 || command == 5) ? STARDUST_SCRIPT_STARTUP_MS : STARDUST_SCRIPT_TIMEOUT_MS) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (scriptConnection != connection || generation != scriptGeneration || request != pendingScript) return;
        platform_script_cancel();
        browser_script_reply(generation, request, NULL, 0, "The sandboxed JavaScript worker timed out.");
    });
    return true;
}

void platform_script_pump(void) {
    @autoreleasepool {
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.02 repeats:NO block:^(NSTimer *unused) { (void)unused; }];
        [NSRunLoop.currentRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        [timer invalidate];
    }
}
