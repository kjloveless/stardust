#ifndef STARDUST_SCRIPT_PLATFORM_H
#define STARDUST_SCRIPT_PLATFORM_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define STARDUST_SCRIPT_SERVICE "org.stardustbrowser.Stardust.Script"
#define STARDUST_SCRIPT_LIMIT (64u * 1024u)
#define STARDUST_SCRIPT_PAGE_LIMIT (2u * 1024u * 1024u + 8192u + 8u)

// Must match Command.load_page in script/wire.zig.
#define STARDUST_SCRIPT_LOAD_PAGE 5u

static inline size_t stardust_script_request_limit(uint32_t command) {
    return command == STARDUST_SCRIPT_LOAD_PAGE ? STARDUST_SCRIPT_PAGE_LIMIT : STARDUST_SCRIPT_LIMIT;
}

static inline uint32_t stardust_script_timeout_ms(uint32_t command) {
    return command == STARDUST_SCRIPT_LOAD_PAGE ? 15000u : 2500u;
}

bool platform_script_send(uint64_t generation, uint64_t request, uint32_t command, uint32_t node, const uint8_t *payload, size_t length);
// A zero token cancels the scheduled callback for the current generation.
bool platform_script_schedule(uint64_t generation, uint64_t token, uint32_t delay_ms);
void platform_script_cancel(void);
void platform_script_pump(void);
void browser_script_timer(uint64_t generation, uint64_t token);
void browser_script_reply(uint64_t generation, uint64_t request, const uint8_t *data, size_t len,
                          const char *problem);

typedef struct StardustScriptWorker StardustScriptWorker;
size_t script_worker_handle(StardustScriptWorker **state, uint32_t command, uint32_t node,
                            const uint8_t *payload, size_t length, uint8_t *output, size_t capacity);
void script_worker_close(StardustScriptWorker **state);
int platform_script_worker_run(void);
#endif
