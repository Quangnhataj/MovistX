#ifndef MOVISTX_MPV_BRIDGE_H
#define MOVISTX_MPV_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mpv_handle mpv_handle;
typedef struct mpv_render_context mpv_render_context;

typedef enum mpv_format {
    MPV_FORMAT_NONE = 0,
    MPV_FORMAT_STRING = 1,
    MPV_FORMAT_OSD_STRING = 2,
    MPV_FORMAT_FLAG = 3,
    MPV_FORMAT_INT64 = 4,
    MPV_FORMAT_DOUBLE = 5,
    MPV_FORMAT_NODE = 6
} mpv_format;

typedef enum mpv_event_id {
    MPV_EVENT_NONE = 0,
    MPV_EVENT_SHUTDOWN = 1,
    MPV_EVENT_LOG_MESSAGE = 2,
    MPV_EVENT_GET_PROPERTY_REPLY = 3,
    MPV_EVENT_SET_PROPERTY_REPLY = 4,
    MPV_EVENT_COMMAND_REPLY = 5,
    MPV_EVENT_START_FILE = 6,
    MPV_EVENT_END_FILE = 7,
    MPV_EVENT_FILE_LOADED = 8,
    MPV_EVENT_IDLE = 11,
    MPV_EVENT_TICK = 14,
    MPV_EVENT_CLIENT_MESSAGE = 16,
    MPV_EVENT_VIDEO_RECONFIG = 17,
    MPV_EVENT_AUDIO_RECONFIG = 18,
    MPV_EVENT_SEEK = 20,
    MPV_EVENT_PLAYBACK_RESTART = 21,
    MPV_EVENT_PROPERTY_CHANGE = 22
} mpv_event_id;

typedef struct mpv_event_property {
    const char *name;
    mpv_format format;
    void *data;
} mpv_event_property;

typedef struct mpv_event_end_file {
    int reason;
    int error;
    int64_t playlist_entry_id;
    int64_t playlist_insert_id;
    int playlist_insert_num_entries;
} mpv_event_end_file;

typedef struct mpv_event_log_message {
    const char *prefix;
    const char *level;
    const char *text;
    int log_level;
} mpv_event_log_message;

typedef struct mpv_event {
    mpv_event_id event_id;
    int error;
    uint64_t reply_userdata;
    void *data;
} mpv_event;

typedef enum mpv_render_param_type {
    MPV_RENDER_PARAM_INVALID = 0,
    MPV_RENDER_PARAM_API_TYPE = 1,
    MPV_RENDER_PARAM_OPENGL_INIT_PARAMS = 2,
    MPV_RENDER_PARAM_OPENGL_FBO = 3,
    MPV_RENDER_PARAM_FLIP_Y = 4,
    MPV_RENDER_PARAM_DEPTH = 5,
    MPV_RENDER_PARAM_ICC_PROFILE = 6,
    MPV_RENDER_PARAM_AMBIENT_LIGHT = 7,
    MPV_RENDER_PARAM_X11_DISPLAY = 8,
    MPV_RENDER_PARAM_WL_DISPLAY = 9,
    MPV_RENDER_PARAM_ADVANCED_CONTROL = 10,
    MPV_RENDER_PARAM_NEXT_FRAME_INFO = 11,
    MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME = 12,
    MPV_RENDER_PARAM_SKIP_RENDERING = 13
} mpv_render_param_type;

typedef struct mpv_render_param {
    mpv_render_param_type type;
    void *data;
} mpv_render_param;

typedef struct mpv_opengl_init_params {
    void *(*get_proc_address)(void *ctx, const char *name);
    void *get_proc_address_ctx;
} mpv_opengl_init_params;

typedef struct mpv_opengl_fbo {
    int fbo;
    int w;
    int h;
    int internal_format;
} mpv_opengl_fbo;

#define MPV_RENDER_UPDATE_FRAME 1

typedef void (*mpv_render_update_fn)(void *cb_ctx);

/* Direct libmpv symbols */
unsigned long mpv_client_api_version(void);
mpv_handle *mpv_create(void);
int mpv_initialize(mpv_handle *ctx);
void mpv_terminate_destroy(mpv_handle *ctx);
void mpv_wakeup(mpv_handle *ctx);
void mpv_free(void *data);
const char *mpv_error_string(int error);
int mpv_set_option_string(mpv_handle *ctx, const char *name, const char *data);
int mpv_set_property_string(mpv_handle *ctx, const char *name, const char *data);
char *mpv_get_property_string(mpv_handle *ctx, const char *name);
int mpv_get_property(mpv_handle *ctx, const char *name, mpv_format format, void *data);
int mpv_observe_property(mpv_handle *mpv, uint64_t reply_userdata, const char *name, mpv_format format);
int mpv_request_log_messages(mpv_handle *ctx, const char *min_level);
int mpv_command(mpv_handle *ctx, const char **args);
int mpv_command_async(mpv_handle *ctx, uint64_t reply_userdata, const char **args);
mpv_event *mpv_wait_event(mpv_handle *ctx, double timeout);

int mpv_render_context_create(mpv_render_context **res, mpv_handle *mpv, mpv_render_param *params);
void mpv_render_context_set_update_callback(mpv_render_context *ctx, mpv_render_update_fn callback, void *callback_ctx);
uint64_t mpv_render_context_update(mpv_render_context *ctx);
int mpv_render_context_render(mpv_render_context *ctx, mpv_render_param *params);
void mpv_render_context_report_swap(mpv_render_context *ctx);
void mpv_render_context_free(mpv_render_context *ctx);

/* C helper wrappers */
int movistx_create_gl_render_context(mpv_handle *mpv, mpv_render_context **out_ctx);
void movistx_free_render_context(mpv_render_context *ctx);
void movistx_set_update_callback(mpv_render_context *ctx, mpv_render_update_fn cb, void *cb_ctx);
uint64_t movistx_render_update(mpv_render_context *ctx);
void movistx_render_report_swap(mpv_render_context *ctx);
int movistx_render_current_fbo(mpv_render_context *ctx, int width, int height, int report_swap);
void movistx_clear_black(void);
int movistx_command_1(mpv_handle *ctx, const char *a0);
int movistx_command_2(mpv_handle *ctx, const char *a0, const char *a1);
int movistx_command_3(mpv_handle *ctx, const char *a0, const char *a1, const char *a2);
int movistx_command_4(mpv_handle *ctx, const char *a0, const char *a1, const char *a2, const char *a3);
int movistx_command_async_2(mpv_handle *ctx, const char *a0, const char *a1);
int movistx_command_async_3(mpv_handle *ctx, const char *a0, const char *a1, const char *a2);
int movistx_read_event_flag(const mpv_event_property *prop);
int64_t movistx_read_event_int64(const mpv_event_property *prop);
double movistx_read_event_double(const mpv_event_property *prop);
const char *movistx_read_event_string(const mpv_event_property *prop);
int movistx_read_end_file_reason(const mpv_event *ev);
int movistx_read_end_file_error(const mpv_event *ev);

#ifdef __cplusplus
}
#endif

#endif
