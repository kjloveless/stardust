#import <Security/Security.h>
#import <dispatch/dispatch.h>
#import <xpc/xpc.h>
#include <dlfcn.h>
#include <time.h>
#include <unistd.h>
#include "../script_platform.h"

static dispatch_queue_t engineQueue;
static dispatch_queue_t watchdogQueue;

static bool sandboxEnabled(void) {
    SecTaskRef self = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!self) return false;
    CFTypeRef sandbox = SecTaskCopyValueForEntitlement(self, CFSTR("com.apple.security.app-sandbox"), NULL);
    CFTypeRef outgoing = SecTaskCopyValueForEntitlement(self, CFSTR("com.apple.security.network.client"), NULL);
    CFTypeRef incoming = SecTaskCopyValueForEntitlement(self, CFSTR("com.apple.security.network.server"), NULL);
    const bool allowed = sandbox == kCFBooleanTrue && outgoing != kCFBooleanTrue && incoming != kCFBooleanTrue;
    if (sandbox) CFRelease(sandbox);
    if (outgoing) CFRelease(outgoing);
    if (incoming) CFRelease(incoming);
    CFRelease(self);
    return allowed;
}

void *platform_jsc_symbol(const char *name) {
    static void *library;
    if (!library) library = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW | RTLD_LOCAL);
    return library ? dlsym(library, name) : NULL;
}

uint64_t platform_script_monotonic_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void acceptPeer(xpc_connection_t peer) {
    xpc_connection_set_target_queue(peer, engineQueue);
    __block StardustScriptWorker *worker = NULL;
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR) {
            script_worker_close(&worker);
            xpc_connection_cancel(peer);
            return;
        }
        if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
        xpc_object_t reply = xpc_dictionary_create_reply(event);
        if (!reply) return;
        const uint64_t opcode = xpc_dictionary_get_uint64(event, "command");
        const uint64_t node = xpc_dictionary_get_uint64(event, "node");
        size_t payloadLength = 0;
        const void *payload = xpc_dictionary_get_data(event, "payload", &payloadLength);
        uint8_t buffer[STARDUST_SCRIPT_LIMIT];
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, watchdogQueue);
        dispatch_source_set_event_handler(timer, ^{ _exit(124); });
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 1800 * NSEC_PER_MSEC),
            DISPATCH_TIME_FOREVER, 20 * NSEC_PER_MSEC);
        dispatch_activate(timer);
        const size_t size = opcode <= UINT32_MAX && node <= UINT32_MAX
            ? script_worker_handle(&worker, (uint32_t)opcode, (uint32_t)node, payload, payloadLength, buffer, sizeof(buffer)) : 0;
        dispatch_source_cancel(timer);
        if (size) xpc_dictionary_set_data(reply, "snapshot", buffer, size);
        else xpc_dictionary_set_string(reply, "problem", "The JavaScript worker rejected the request.");
        xpc_connection_send_message(peer, reply);
    });
    xpc_connection_resume(peer);
}

int platform_script_worker_run(void) {
    if (!sandboxEnabled()) return 1;
    engineQueue = dispatch_queue_create("org.stardustbrowser.Stardust.Script.engine", DISPATCH_QUEUE_SERIAL);
    watchdogQueue = dispatch_queue_create("org.stardustbrowser.Stardust.Script.watchdog", DISPATCH_QUEUE_SERIAL);
    xpc_main(acceptPeer);
}
