#ifndef STARDUST_PLATFORM_H
#define STARDUST_PLATFORM_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    float x, y, width, height;
} StardustRect;

int platform_run(void);
void platform_state(const char *title, const char *url, bool back, bool forward, bool loading, const char *message);
void platform_redraw(float document_width, float document_height, float scroll_to);
bool platform_request(uint64_t id, const char *url, size_t limit, const uint8_t *body, size_t body_length, const char *cookie,
                      const char *etag, const char *modified);
bool platform_schedule_frame(uint64_t generation);
void browser_frame(uint64_t generation);
void browser_cache_path(const char *path);
void browser_report(void);

typedef struct {
    const char *title;
    bool disabled;
} StardustFormChoice;

void platform_form_open(uint32_t id, StardustRect rect, int kind, const char *value, const char *hint, bool read_only);
void platform_form_position(StardustRect rect);
void platform_form_close(void);
void platform_form_page_focus(void);
void platform_form_reveal(StardustRect rect);
uint32_t platform_form_choose(StardustRect rect, const StardustFormChoice *choices, size_t count);
void *platform_jsc_symbol(const char *name);
enum { STARDUST_SANS, STARDUST_SERIF, STARDUST_MONOSPACE };
typedef struct {
    float size;
    uint8_t family;
    bool bold, italic;
} StardustFont;

float platform_measure(const char *text, size_t len, StardustFont font);
void platform_text(void *canvas, StardustRect rect, const char *text, size_t len, StardustFont font, uint32_t color);
enum { STARDUST_MOVE, STARDUST_LINE, STARDUST_CUBIC, STARDUST_CLOSE };
typedef struct {
    uint32_t kind;
    float x, y, x1, y1, x2, y2;
} StardustSegment;

void platform_path(void *canvas, StardustRect rect, const StardustSegment *segments, size_t count, uint32_t fill);
void platform_box(void *canvas, StardustRect rect, uint32_t background, uint32_t border, float thickness, float radius);
void platform_push_clip(void *canvas, StardustRect rect);
void platform_pop_clip(void *canvas);
void platform_fill(void *canvas, StardustRect rect, uint32_t color);
void *platform_image_open(const uint8_t *bytes, size_t len, float *width, float *height);
void platform_image_close(void *image);
void platform_image_draw(void *canvas, StardustRect rect, void *image);

void browser_start(void);
void browser_shutdown(void);
void browser_address(const char *address);
void browser_step(bool forward);
bool browser_has_page_link(bool forward);
void browser_follow_page_link(bool forward);
void browser_reload(void);
void browser_demo(void);
bool browser_check_jsc(void);
bool browser_check_navigation(void);
int browser_probe_status(void);
int browser_probe_image_count(void);
#ifdef __APPLE__
void platform_cancel_request(uint64_t id);
const uint8_t *browser_image_result_html(size_t *length);
bool browser_replay_images(const char *address, const uint8_t *bytes, size_t length);
uint64_t browser_verification_generation(void);
bool browser_verification_target(uint64_t generation, const char *url, bool result);
void browser_verification_result(uint64_t generation, const char *url, const uint8_t *bytes, size_t length,
                                 const char *content_type, const char *csp, const char *const *cookies, size_t cookie_count);
void browser_verification_cookies(uint64_t generation, void *context);
void platform_verification_cookie(void *context, const char *field);
#endif
void browser_resize(float width);
void browser_paint(void *canvas, float top, float height);
void browser_click(float x, float y);
bool browser_interactive(float x, float y);
const char *browser_link_at(float x, float y);
void browser_form_edit(uint32_t id, const char *text);
void browser_form_end(uint32_t id);
bool browser_form_key(int key);
bool browser_check_controlled_script(void);
bool browser_replay_scripts(const char *path, const uint8_t *data, size_t length, const char *csp);
bool browser_set_script_origin(const char *origin);
typedef struct {
    const char *control, *vary, *etag, *modified, *date, *age, *expires;
} StardustCacheHeaders;
void browser_network_response(uint64_t id, unsigned status, const char *location, const char *type,
                              const uint8_t *data, size_t length, const char *error, const char *csp,
                              const char *const *set_cookies, size_t set_cookie_count, const StardustCacheHeaders *cache);
void browser_response_with_headers(uint64_t id, unsigned status, const char *location, const char *type,
                                   const uint8_t *data, size_t length, const char *error, const char *csp,
                                   const char *const *set_cookies, size_t set_cookie_count);
#endif
