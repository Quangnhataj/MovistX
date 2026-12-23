#define GL_SILENCE_DEPRECATION
#include "mpv_bridge.h"
#include <CoreFoundation/CoreFoundation.h>
#include <OpenGL/gl3.h>
#include <string.h>

static void *movistx_get_proc_address(void *ctx, const char *name) {
    (void)ctx;
    if (!name) return NULL;
    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR("com.apple.opengl"));
    if (!bundle) return NULL;
    CFStringRef symbolName = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingASCII);
    if (!symbolName) return NULL;
    void *addr = CFBundleGetFunctionPointerForName(bundle, symbolName);
    CFRelease(symbolName);
    return addr;
}

int movistx_create_gl_render_context(mpv_handle *mpv, mpv_render_context **out_ctx) {
    if (!mpv || !out_ctx) return -1;
    mpv_opengl_init_params gl_init = {
        .get_proc_address = movistx_get_proc_address,
        .get_proc_address_ctx = NULL
    };
    int adv = 1;
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_API_TYPE, (void *)"opengl" },
        { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl_init },
        { MPV_RENDER_PARAM_ADVANCED_CONTROL, &adv },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };
    return mpv_render_context_create(out_ctx, mpv, params);
}

void movistx_free_render_context(mpv_render_context *ctx) {
    if (!ctx) return;
    mpv_render_context_set_update_callback(ctx, NULL, NULL);
    mpv_render_context_free(ctx);
}

void movistx_set_update_callback(mpv_render_context *ctx, mpv_render_update_fn cb, void *cb_ctx) {
    if (!ctx) return;
    mpv_render_context_set_update_callback(ctx, cb, cb_ctx);
}

uint64_t movistx_render_update(mpv_render_context *ctx) {
    if (!ctx) return 0;
    return mpv_render_context_update(ctx);
}

void movistx_render_report_swap(mpv_render_context *ctx) {
    if (!ctx) return;
    mpv_render_context_report_swap(ctx);
}

int movistx_render_current_fbo(mpv_render_context *ctx, int width, int height, int report_swap) {
    if (!ctx || width <= 0 || height <= 0) {
        glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glFlush();
        return 0;
    }
    GLint fbo = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
    mpv_opengl_fbo mpfbo = {
        .fbo = (int)fbo,
        .w = width,
        .h = height,
        .internal_format = 0
    };
    int flip_y = 1;
    int block_for_target = 0;
    mpv_render_param params[] = {
        { MPV_RENDER_PARAM_OPENGL_FBO, &mpfbo },
        { MPV_RENDER_PARAM_FLIP_Y, &flip_y },
        { MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block_for_target },
        { MPV_RENDER_PARAM_INVALID, NULL }
    };
    int rc = mpv_render_context_render(ctx, params);
    glFlush();
    if (report_swap) {
        mpv_render_context_report_swap(ctx);
    }
    return rc;
}

void movistx_clear_black(void) {
    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    glFlush();
}

int movistx_command_1(mpv_handle *ctx, const char *a0) {
    if (!ctx || !a0) return -1;
    const char *args[] = { a0, NULL };
    return mpv_command(ctx, args);
}

int movistx_command_2(mpv_handle *ctx, const char *a0, const char *a1) {
    if (!ctx || !a0 || !a1) return -1;
    const char *args[] = { a0, a1, NULL };
    return mpv_command(ctx, args);
}

int movistx_command_3(mpv_handle *ctx, const char *a0, const char *a1, const char *a2) {
    if (!ctx || !a0 || !a1 || !a2) return -1;
    const char *args[] = { a0, a1, a2, NULL };
    return mpv_command(ctx, args);
}

int movistx_command_4(mpv_handle *ctx, const char *a0, const char *a1, const char *a2, const char *a3) {
    if (!ctx || !a0 || !a1 || !a2 || !a3) return -1;
    const char *args[] = { a0, a1, a2, a3, NULL };
    return mpv_command(ctx, args);
}

int movistx_command_async_2(mpv_handle *ctx, const char *a0, const char *a1) {
    if (!ctx || !a0 || !a1) return -1;
    const char *args[] = { a0, a1, NULL };
    return mpv_command_async(ctx, 0, args);
}

int movistx_command_async_3(mpv_handle *ctx, const char *a0, const char *a1, const char *a2) {
    if (!ctx || !a0 || !a1 || !a2) return -1;
    const char *args[] = { a0, a1, a2, NULL };
    return mpv_command_async(ctx, 0, args);
}

int movistx_read_event_flag(const mpv_event_property *prop) {
    if (!prop || prop->format != MPV_FORMAT_FLAG || !prop->data) return 0;
    return *(const int *)prop->data;
}

int64_t movistx_read_event_int64(const mpv_event_property *prop) {
    if (!prop || prop->format != MPV_FORMAT_INT64 || !prop->data) return 0;
    return *(const int64_t *)prop->data;
}

double movistx_read_event_double(const mpv_event_property *prop) {
    if (!prop || prop->format != MPV_FORMAT_DOUBLE || !prop->data) return 0.0;
    return *(const double *)prop->data;
}

const char *movistx_read_event_string(const mpv_event_property *prop) {
    if (!prop || prop->format != MPV_FORMAT_STRING || !prop->data) return NULL;
    return *(const char * const *)prop->data;
}

int movistx_read_end_file_reason(const mpv_event *ev) {
    if (!ev || ev->event_id != MPV_EVENT_END_FILE || !ev->data) return -1;
    return ((const mpv_event_end_file *)ev->data)->reason;
}

int movistx_read_end_file_error(const mpv_event *ev) {
    if (!ev || ev->event_id != MPV_EVENT_END_FILE || !ev->data) return 0;
    return ((const mpv_event_end_file *)ev->data)->error;
}
