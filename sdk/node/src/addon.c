/* Node-API bridge to the AgentCore C ABI (sdk/metask/agentcore.h).
 *
 * The addon loads the AgentCore shared library at run time, validates the
 * exact ABI revision with the header's own compatibility check, and exposes
 * a small set of functions that index.js wraps into the public API.
 *
 * Threading: a Run executes on a dedicated thread (never the libuv pool, which
 * a long agent Run would starve). AgentCore callbacks arrive on AgentCore
 * threads and are forwarded to JavaScript through one thread-safe function per
 * Session (events, UI requests, Run completion: one queue, so every event of a
 * Run reaches JavaScript before its completion) and one per Runtime (host tool
 * calls). Tool calls and UI requests block their AgentCore thread until
 * JavaScript answers through completeCall(); the JavaScript thread itself never
 * blocks on a Run. */

#ifdef __linux__
#define _POSIX_C_SOURCE 200809L
#endif
#define NAPI_VERSION 8
#include <node_api.h>

#include <metask/agentcore.h>

#include "platform.h"

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static _Atomic(const metask_agentcore_api_v1 *) g_api_ptr = NULL;
static mutex_t g_api_mutex = MUTEX_INITIALIZER;

static inline const metask_agentcore_api_v1 *loaded_api(void) {
    return atomic_load_explicit(&g_api_ptr, memory_order_acquire);
}

#define g_api (loaded_api())

/* ---------- small helpers ---------- */

static const char *status_name(uint32_t status) {
    switch (status) {
    case METASK_AGENTCORE_STATUS_OK: return "OK";
    case METASK_AGENTCORE_STATUS_INVALID_ARGUMENT: return "INVALID_ARGUMENT";
    case METASK_AGENTCORE_STATUS_OUT_OF_MEMORY: return "OUT_OF_MEMORY";
    case METASK_AGENTCORE_STATUS_BUSY: return "BUSY";
    case METASK_AGENTCORE_STATUS_STALE_RUN: return "STALE_RUN";
    case METASK_AGENTCORE_STATUS_TOO_LATE: return "TOO_LATE";
    case METASK_AGENTCORE_STATUS_INVALID_STATE: return "INVALID_STATE";
    case METASK_AGENTCORE_STATUS_CORE_ERROR: return "CORE_ERROR";
    case METASK_AGENTCORE_STATUS_CALLBACK_FAILED: return "CALLBACK_FAILED";
    case METASK_AGENTCORE_STATUS_INTERNAL_ERROR: return "INTERNAL_ERROR";
    case METASK_AGENTCORE_STATUS_RESOURCE_LIMIT: return "RESOURCE_LIMIT";
    case METASK_AGENTCORE_STATUS_SKILL_CATALOG_INVALID: return "SKILL_CATALOG_INVALID";
    case METASK_AGENTCORE_STATUS_STALE_CATALOG: return "STALE_CATALOG";
    case METASK_AGENTCORE_STATUS_SKILL_NOT_FOUND: return "SKILL_NOT_FOUND";
    case METASK_AGENTCORE_STATUS_INVALID_SKILL_ARGUMENTS: return "INVALID_SKILL_ARGUMENTS";
    case METASK_AGENTCORE_STATUS_SKILL_POLICY_VIOLATION: return "SKILL_POLICY_VIOLATION";
    case METASK_AGENTCORE_STATUS_SKILL_UNAVAILABLE: return "SKILL_UNAVAILABLE";
    case METASK_AGENTCORE_STATUS_STALE_COMPACT: return "STALE_COMPACT";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_BUDGET_REQUIRED: return "CHECKPOINT_BUDGET_REQUIRED";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_CORRUPT: return "CHECKPOINT_CORRUPT";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_UNSUPPORTED: return "CHECKPOINT_UNSUPPORTED";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_INCOMPATIBLE: return "CHECKPOINT_INCOMPATIBLE";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_IO: return "CHECKPOINT_IO";
    case METASK_AGENTCORE_STATUS_LOGICAL_SESSION_CONFLICT: return "LOGICAL_SESSION_CONFLICT";
    case METASK_AGENTCORE_STATUS_MCP_NOT_REFRESHED: return "MCP_NOT_REFRESHED";
    case METASK_AGENTCORE_STATUS_INVALID_MCP_SELECTION: return "INVALID_MCP_SELECTION";
    case METASK_AGENTCORE_STATUS_SKILL_CATALOG_INCOMPLETE: return "SKILL_CATALOG_INCOMPLETE";
    case METASK_AGENTCORE_STATUS_IMAGE_INPUT_UNSUPPORTED: return "IMAGE_INPUT_UNSUPPORTED";
    case METASK_AGENTCORE_STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN: return "IMAGE_INPUT_CAPABILITY_UNKNOWN";
    case METASK_AGENTCORE_STATUS_GOAL_CONFLICT: return "GOAL_CONFLICT";
    case METASK_AGENTCORE_STATUS_MESSAGE_POSITION_OUT_OF_RANGE: return "MESSAGE_POSITION_OUT_OF_RANGE";
    case METASK_AGENTCORE_STATUS_NOT_USER_MESSAGE: return "NOT_USER_MESSAGE";
    case METASK_AGENTCORE_STATUS_MESSAGE_POSITION_COMPACTED: return "MESSAGE_POSITION_COMPACTED";
    case METASK_AGENTCORE_STATUS_CONFIG_CONFLICT: return "CONFIG_CONFLICT";
    case METASK_AGENTCORE_STATUS_CHECKPOINT_SUPERSEDED: return "CHECKPOINT_SUPERSEDED";
    case METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED: return "TRANSCRIPT_FORMAT_UNSUPPORTED";
    case METASK_AGENTCORE_STATUS_SESSION_HANDOFF_IN_PROGRESS: return "SESSION_HANDOFF_IN_PROGRESS";
    default: return "STATUS_ERROR";
    }
}

typedef struct {
    uint8_t *ptr;
    size_t len;
} owned_t;

static owned_t copy_bytes(const void *ptr, size_t len) {
    owned_t out = {NULL, 0};
    if (ptr == NULL || len == 0) return out;
    out.ptr = (uint8_t *)malloc(len);
    if (out.ptr == NULL) return out;
    memcpy(out.ptr, ptr, len);
    out.len = len;
    return out;
}

static metask_agentcore_bytes_view_v1 view_of(const owned_t *bytes) {
    metask_agentcore_bytes_view_v1 view = {NULL, 0};
    if (bytes != NULL && bytes->ptr != NULL && bytes->len != 0) {
        view.ptr = bytes->ptr;
        view.len = bytes->len;
    }
    return view;
}

/* Throws a JS Error whose `code` is the status name and whose message carries
 * the library diagnostic, then releases the diagnostic. */
static void throw_status(napi_env env, const char *operation, uint32_t status,
                         metask_agentcore_owned_bytes_v1 *diagnostic) {
    char message[1024];
    int used = snprintf(message, sizeof(message), "%s failed: %s", operation, status_name(status));
    if (diagnostic != NULL && diagnostic->ptr != NULL && diagnostic->len != 0 && used > 0 &&
        (size_t)used < sizeof(message) - 3) {
        size_t room = sizeof(message) - (size_t)used - 3;
        size_t take = diagnostic->len < room ? (size_t)diagnostic->len : room;
        memcpy(message + used, ": ", 2);
        memcpy(message + used + 2, diagnostic->ptr, take);
        message[used + 2 + take] = '\0';
    }
    napi_value error, code, text, value;
    napi_create_string_utf8(env, status_name(status), NAPI_AUTO_LENGTH, &code);
    napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &text);
    napi_create_error(env, code, text, &error);
    napi_create_uint32(env, status, &value);
    napi_set_named_property(env, error, "status", value);
    napi_create_string_utf8(env, diagnostic && diagnostic->ptr ? (const char *)diagnostic->ptr : "",
                            diagnostic ? (size_t)diagnostic->len : 0, &value);
    napi_set_named_property(env, error, "diagnostic", value);
    if (diagnostic != NULL) g_api->buffer_release(diagnostic);
    napi_throw(env, error);
}

static int get_string(napi_env env, napi_value value, owned_t *out) {
    size_t len = 0;
    out->ptr = NULL;
    out->len = 0;
    napi_valuetype type;
    if (napi_typeof(env, value, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    if (type != napi_string) {
        napi_throw_type_error(env, NULL, "expected a string");
        return 0;
    }
    if (napi_get_value_string_utf8(env, value, NULL, 0, &len) != napi_ok) return 0;
    if (len == 0) return 1;
    out->ptr = (uint8_t *)malloc(len + 1);
    if (out->ptr == NULL) {
        napi_throw_error(env, NULL, "out of memory");
        return 0;
    }
    if (napi_get_value_string_utf8(env, value, (char *)out->ptr, len + 1, &len) != napi_ok) {
        free(out->ptr);
        out->ptr = NULL;
        return 0;
    }
    out->len = len;
    return 1;
}

static int get_property_string(napi_env env, napi_value object, const char *name, owned_t *out) {
    napi_value value;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return 0;
    return get_string(env, value, out);
}

static int get_property_u32(napi_env env, napi_value object, const char *name, uint32_t *out) {
    napi_value value;
    napi_valuetype type;
    *out = 0;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return 0;
    if (napi_typeof(env, value, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    return napi_get_value_uint32(env, value, out) == napi_ok;
}

static bool get_u64(napi_env env, napi_value value, const char *name, uint64_t *out) {
    bool lossless = false;
    char message[96];
    if (!value || napi_get_value_bigint_uint64(env, value, out, &lossless) != napi_ok) {
        snprintf(message, sizeof(message), "%s must be a bigint", name);
        napi_throw_type_error(env, NULL, message);
        return false;
    }
    if (!lossless) {
        snprintf(message, sizeof(message), "%s must fit in a uint64", name);
        napi_throw_range_error(env, NULL, message);
        return false;
    }
    return true;
}

static bool get_property_u64(napi_env env, napi_value object, const char *name, uint64_t *out) {
    napi_value value;
    napi_valuetype type;
    if (napi_get_named_property(env, object, name, &value) != napi_ok ||
        napi_typeof(env, value, &type) != napi_ok) return false;
    return type == napi_undefined || get_u64(env, value, name, out);
}

static bool get_optional_object(napi_env env, napi_value object, const char *name, napi_value *out) {
    napi_valuetype type;
    bool array = false;
    if (napi_get_named_property(env, object, name, out) != napi_ok ||
        napi_typeof(env, *out, &type) != napi_ok) return false;
    if (type == napi_undefined) {
        *out = NULL;
        return true;
    }
    if (type == napi_object && napi_is_array(env, *out, &array) == napi_ok && !array) return true;
    char message[96];
    snprintf(message, sizeof(message), "%s must be an object", name);
    napi_throw_type_error(env, NULL, message);
    return false;
}

/* A list of strings kept alive together with the views that borrow them. */
typedef struct {
    owned_t *items;
    metask_agentcore_bytes_view_v1 *views;
    uint32_t count;
} string_list_t;

static void free_list(string_list_t *list) {
    for (uint32_t i = 0; i < list->count; i++) free(list->items[i].ptr);
    free(list->items);
    free(list->views);
    memset(list, 0, sizeof(*list));
}

static int get_string_list(napi_env env, napi_value object, const char *name, string_list_t *out) {
    napi_value array;
    napi_valuetype type;
    bool is_array = false;
    memset(out, 0, sizeof(*out));
    if (napi_get_named_property(env, object, name, &array) != napi_ok) return 0;
    if (napi_typeof(env, array, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    if (napi_is_array(env, array, &is_array) != napi_ok || !is_array) {
        napi_throw_type_error(env, NULL, "expected an array of strings");
        return 0;
    }
    uint32_t count = 0;
    if (napi_get_array_length(env, array, &count) != napi_ok) return 0;
    if (count == 0) return 1;
    out->items = (owned_t *)calloc(count, sizeof(owned_t));
    out->views = (metask_agentcore_bytes_view_v1 *)calloc(count, sizeof(metask_agentcore_bytes_view_v1));
    if (out->items == NULL || out->views == NULL) {
        free_list(out);
        napi_throw_error(env, NULL, "out of memory");
        return 0;
    }
    for (uint32_t i = 0; i < count; i++) {
        napi_value element;
        if (napi_get_element(env, array, i, &element) != napi_ok ||
            !get_string(env, element, &out->items[i])) {
            out->count = i;
            free_list(out);
            return 0;
        }
        out->views[i] = view_of(&out->items[i]);
        out->count = i + 1;
    }
    return 1;
}

typedef struct {
    owned_t *names;
    metask_agentcore_model_capability_v1 *entries;
    metask_agentcore_model_profile_v1 *profiles;
    uint32_t count;
} model_capabilities_t;

static void free_model_capabilities(model_capabilities_t *list) {
    for (uint32_t i = 0; i < list->count; i++) free(list->names[i].ptr);
    free(list->names);
    free(list->entries);
    free(list->profiles);
    memset(list, 0, sizeof(*list));
}

static int get_model_capabilities(napi_env env, napi_value object, const char *name, model_capabilities_t *out) {
    napi_value array;
    napi_valuetype type;
    bool is_array = false;
    memset(out, 0, sizeof(*out));
    if (napi_get_named_property(env, object, name, &array) != napi_ok) return 0;
    if (napi_typeof(env, array, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    if (napi_is_array(env, array, &is_array) != napi_ok || !is_array) {
        napi_throw_type_error(env, NULL, "expected an array of model capabilities");
        return 0;
    }
    uint32_t count = 0;
    if (napi_get_array_length(env, array, &count) != napi_ok) return 0;
    if (count == 0) return 1;
    out->names = (owned_t *)calloc(count, sizeof(owned_t));
    out->entries = (metask_agentcore_model_capability_v1 *)calloc(count, sizeof(metask_agentcore_model_capability_v1));
    out->profiles = (metask_agentcore_model_profile_v1 *)calloc(count, sizeof(metask_agentcore_model_profile_v1));
    if (out->names == NULL || out->entries == NULL || out->profiles == NULL) {
        free_model_capabilities(out);
        napi_throw_error(env, NULL, "out of memory");
        return 0;
    }
    for (uint32_t i = 0; i < count; i++) {
        napi_value element;
        uint32_t max_input_tokens = 0, max_tokens = 0;
        metask_agentcore_model_capability_v1 *entry = &out->entries[i];
        out->count = i + 1;
        if (napi_get_element(env, array, i, &element) != napi_ok ||
            !get_property_string(env, element, "model", &out->names[i]) ||
            !get_property_u32(env, element, "imageInput", &entry->image_input_code) ||
            !get_property_u32(env, element, "maxInputTokens", &max_input_tokens) ||
            !get_property_u32(env, element, "maxTokens", &max_tokens)) {
            free_model_capabilities(out);
            return 0;
        }
        entry->struct_size = (uint32_t)sizeof(*entry);
        entry->model = view_of(&out->names[i]);
        if (max_input_tokens != 0 || max_tokens != 0) {
            metask_agentcore_model_profile_v1 *profile = &out->profiles[i];
            profile->struct_size = (uint32_t)sizeof(*profile);
            profile->max_input_tokens = max_input_tokens;
            profile->max_tokens = max_tokens;
            entry->profile = profile;
        }
    }
    return 1;
}

typedef struct {
    metask_agentcore_prompt_profile_v1 value;
    metask_agentcore_prompt_section_v1 *sections;
    owned_t *strings;
    uint32_t count;
} prompt_profile_t;

static void free_prompt_profile(prompt_profile_t *profile) {
    if (profile->strings != NULL) for (uint32_t i = 0; i < profile->count * 2; ++i) free(profile->strings[i].ptr);
    free(profile->strings);
    free(profile->sections);
    memset(profile, 0, sizeof(*profile));
}

static int get_prompt_profile(napi_env env, napi_value array, prompt_profile_t *out) {
    memset(out, 0, sizeof(*out));
    uint32_t count = 0;
    if (napi_get_array_length(env, array, &count) != napi_ok) {
        napi_throw_type_error(env, NULL, "promptProfile must be an array");
        return 0;
    }
    if (count > 0) {
        out->sections = (metask_agentcore_prompt_section_v1 *)calloc(count, sizeof(*out->sections));
        out->strings = (owned_t *)calloc((size_t)count * 2, sizeof(*out->strings));
        if (out->sections == NULL || out->strings == NULL) {
            free_prompt_profile(out);
            napi_throw_error(env, NULL, "out of memory");
            return 0;
        }
        out->count = count;
    }
    for (uint32_t i = 0; i < count; ++i) {
        napi_value section, order;
        metask_agentcore_prompt_section_v1 *entry = &out->sections[i];
        if (napi_get_element(env, array, i, &section) != napi_ok ||
            !get_property_u32(env, section, "opCode", &entry->op_code) ||
            !get_property_string(env, section, "id", &out->strings[i * 2]) ||
            napi_get_named_property(env, section, "order", &order) != napi_ok ||
            napi_get_value_int64(env, order, &entry->order) != napi_ok ||
            !get_property_string(env, section, "text", &out->strings[i * 2 + 1]) ||
            !get_property_u32(env, section, "interpolate", &entry->interpolate)) {
            free_prompt_profile(out);
            return 0;
        }
        entry->struct_size = (uint32_t)sizeof(*entry);
        entry->id = view_of(&out->strings[i * 2]);
        entry->text = view_of(&out->strings[i * 2 + 1]);
    }
    out->value.struct_size = (uint32_t)sizeof(out->value);
    out->value.sections = out->sections;
    out->value.section_count = count;
    return 1;
}

static int get_property_prompt_profile(napi_env env, napi_value object, const char *name, prompt_profile_t *out) {
    napi_value value;
    napi_valuetype type;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return 0;
    if (napi_typeof(env, value, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    return get_prompt_profile(env, value, out);
}

/* ---------- blocking calls into JavaScript (tool calls, UI requests) ---------- */

typedef struct {
    mutex_t mutex;
    cond_t cond;
    int done;
    uint32_t status;
    uint32_t media;
    owned_t result;
} pending_t;

static void pending_init(pending_t *pending) {
    mutex_init(&pending->mutex);
    cond_init(&pending->cond);
    pending->done = 0;
    pending->status = 0;
    pending->media = 0;
    pending->result.ptr = NULL;
    pending->result.len = 0;
}

static void pending_finish_media(pending_t *pending, uint32_t status, owned_t result, uint32_t media) {
    mutex_lock(&pending->mutex);
    if (!pending->done) {
        pending->status = status;
        pending->media = media;
        pending->result = result;
        pending->done = 1;
        result.ptr = NULL;
    }
    cond_broadcast(&pending->cond);
    mutex_unlock(&pending->mutex);
    free(result.ptr);
}

static void pending_finish(pending_t *pending, uint32_t status, owned_t result) {
    pending_finish_media(pending, status, result, 0);
}

static int pending_finished(pending_t *pending) {
    mutex_lock(&pending->mutex);
    int done = pending->done;
    mutex_unlock(&pending->mutex);
    return done;
}

static napi_status dispatch_locked(napi_threadsafe_function *channel, void *message) {
    if (!*channel) return napi_closing;
    napi_status status = napi_call_threadsafe_function(*channel, message, napi_tsfn_nonblocking);
    if (status == napi_closing) *channel = NULL;
    return status;
}

static void release_locked(napi_threadsafe_function *channel, napi_threadsafe_function_release_mode mode) {
    if (*channel) napi_release_threadsafe_function(*channel, mode);
    *channel = NULL;
}

static bool ref_locked(napi_env env, napi_threadsafe_function *channel, bool ref) {
    if (!*channel) return false;
    napi_status status = ref ? napi_ref_threadsafe_function(env, *channel) : napi_unref_threadsafe_function(env, *channel);
    if (status == napi_closing) *channel = NULL;
    return status == napi_ok;
}

typedef struct host_call_s {
    pending_t pending;
    uint64_t max_bytes;
    const metask_agentcore_bytes_view_v1 *chunk;
    uint32_t write_status;
    metask_agentcore_session *session;
    owned_t session_id;
    uint64_t run_id;
    owned_t job_id;
    struct host_call_s *next;
    int linked;
    atomic_uint refs;
} host_call_t;

enum message_kind { MSG_EVENT = 1, MSG_UI = 2, MSG_DONE = 3, MSG_TOOL = 4, MSG_PENDING_INPUT = 5, MSG_REQUEST_GATE = 6, MSG_CONSTRAINT_RELEASE = 7, MSG_RUN_THREAD_HOLD = 8 };

typedef struct {
    enum message_kind kind;
    owned_t data;           /* event JSON, UI request JSON, tool arguments */
    pending_t *pending;     /* MSG_UI, MSG_TOOL */
    host_call_t *host_call;
    uint32_t tool_index;    /* MSG_TOOL */
    uint32_t status;        /* MSG_DONE */
    int is_run_event;
    uint64_t run_id;
    uint64_t constraint_id;
    uint64_t max_input_tokens;
    uint64_t max_output_tokens;
    metask_agentcore_run_result_v1 result; /* MSG_DONE */
} message_t;

typedef struct session_call_s {
    pending_t pending;
    atomic_uint refs;
    uint32_t failure;
    struct session_call_s *next;
} session_call_t;

static void session_call_release(session_call_t *call) {
    if (atomic_fetch_sub(&call->refs, 1) != 1) return;
    mutex_destroy(&call->pending.mutex);
    cond_destroy(&call->pending.cond);
    free(call->pending.result.ptr);
    free(call);
}

static void session_call_finalize(napi_env env, void *data, void *hint) {
    session_call_release(data);
}

static void host_call_retain(host_call_t *call) {
    atomic_fetch_add(&call->refs, 1);
}

static void host_call_release(host_call_t *call) {
    if (atomic_fetch_sub(&call->refs, 1) != 1) return;
    mutex_destroy(&call->pending.mutex);
    cond_destroy(&call->pending.cond);
    free(call->session_id.ptr);
    free(call->job_id.ptr);
    free(call);
}

static void host_call_finalize(napi_env env, void *data, void *hint) {
    (void)env;
    (void)data;
    host_call_release((host_call_t *)hint);
}

static host_call_t *host_call_create(const metask_agentcore_run_context_v1 *run) {
    host_call_t *call = (host_call_t *)calloc(1, sizeof(host_call_t));
    if (call == NULL) return NULL;
    pending_init(&call->pending);
    call->session = run->session;
    call->run_id = run->run_id;
    call->session_id = copy_bytes(run->session_id.ptr, (size_t)run->session_id.len);
    call->job_id = copy_bytes(run->job_id.ptr, (size_t)run->job_id.len);
    atomic_init(&call->refs, 1);
    if (call->session_id.len != run->session_id.len || call->job_id.len != run->job_id.len) {
        host_call_release(call);
        return NULL;
    }
    return call;
}

static napi_value make_string(napi_env env, const owned_t *bytes) {
    napi_value value = NULL;
    napi_create_string_utf8(env, bytes->ptr ? (const char *)bytes->ptr : "", bytes->len, &value);
    return value;
}

struct runtime_s;
struct session_s;
typedef struct mcp_call_s mcp_call_t;

static void session_terminate_active(struct session_s *session);
static void runtime_terminate_active_sessions(struct runtime_s *runtime);

static napi_value env_alive_noop(napi_env env, napi_callback_info info) {
    (void)env;
    (void)info;
    return NULL;
}

static bool js_env_terminating(napi_env env) {
    napi_value ignored, undef, fn;
    napi_get_and_clear_last_exception(env, &ignored);
    if (napi_get_undefined(env, &undef) != napi_ok ||
        napi_create_function(env, NULL, 0, env_alive_noop, NULL, &fn) != napi_ok) {
        napi_get_and_clear_last_exception(env, &ignored);
        return true;
    }
    if (napi_call_function(env, undef, fn, 0, NULL, NULL) == napi_ok) return false;
    napi_get_and_clear_last_exception(env, &ignored);
    return true;
}

typedef enum { MCP_OPEN, MCP_REQUEST, MCP_TOOL, MCP_NOTIFY, MCP_CLOSE, MCP_ABORT } mcp_kind_t;

static _Thread_local napi_env mcp_js_env;

typedef struct {
    mutex_t mutex;
    napi_threadsafe_function tsfn;
    struct runtime_s *runtime;
    mcp_call_t *calls;
    unsigned owners;
    bool finalized;
    bool cleanup_registered;
} mcp_dispatch_t;

static uint32_t mcp_failure(mcp_kind_t kind) {
    if (kind == MCP_OPEN) return METASK_AGENTCORE_MCP_OPEN_FATAL;
    if (kind == MCP_NOTIFY) return METASK_AGENTCORE_MCP_NOTIFY_FAILED;
    return METASK_AGENTCORE_MCP_EXCHANGE_FATAL;
}

static void mcp_dispatch_unlock(mcp_dispatch_t *dispatch) {
    bool dispose = dispatch->finalized && !dispatch->owners;
    mutex_unlock(&dispatch->mutex);
    if (dispose) {
        mutex_destroy(&dispatch->mutex);
        free(dispatch);
    }
}

typedef struct {
    mcp_kind_t kind;
    uint64_t id;
    bool keep_alive;
} mcp_message_t;

struct mcp_call_s {
    mcp_message_t message;
    pending_t pending;
    atomic_uint refs;
    uint32_t timeout_ms;
    uint64_t deadline;
    uint32_t purpose, era;
    uint64_t connection_id;
    owned_t request;
    uint64_t max_bytes;
    const metask_agentcore_host_result_sink_v1 *sink;
    uint32_t http_status;
    struct mcp_call_s *next;
};

static void mcp_cleanup(void *data) {
    mcp_dispatch_t *dispatch = data;
    mutex_lock(&dispatch->mutex);
    dispatch->cleanup_registered = false;
    struct runtime_s *runtime = dispatch->runtime;
    mutex_unlock(&dispatch->mutex);
    if (runtime) runtime_terminate_active_sessions(runtime);
    mutex_lock(&dispatch->mutex);
    release_locked(&dispatch->tsfn, napi_tsfn_abort);
    for (mcp_call_t *call = dispatch->calls; call; call = call->next)
        pending_finish(&call->pending, mcp_failure(call->message.kind), (owned_t){0});
    mutex_unlock(&dispatch->mutex);
}

static void mcp_dispatch_finalize(napi_env env, void *data, void *hint) {
    mcp_dispatch_t *dispatch = data;
    mutex_lock(&dispatch->mutex);
    if (dispatch->cleanup_registered) {
        napi_remove_env_cleanup_hook(env, mcp_cleanup, dispatch);
        dispatch->cleanup_registered = false;
    }
    dispatch->runtime = NULL;
    dispatch->finalized = true;
    mcp_dispatch_unlock(dispatch);
}

static void mcp_call_release(mcp_call_t *call) {
    if (atomic_fetch_sub(&call->refs, 1) != 1) return;
    mutex_destroy(&call->pending.mutex);
    cond_destroy(&call->pending.cond);
    free(call->request.ptr);
    free(call->pending.result.ptr);
    free(call);
}

static void mcp_call_finalize(napi_env env, void *data, void *hint) {
    mcp_call_release(data);
}

static void mcp_abort_runtime_if_terminating(napi_env env, mcp_dispatch_t *dispatch) {
    if (!env || !js_env_terminating(env)) return;
    struct runtime_s *runtime = NULL;
    mutex_lock(&dispatch->mutex);
    runtime = dispatch->runtime;
    mutex_unlock(&dispatch->mutex);
    if (runtime) runtime_terminate_active_sessions(runtime);
}

static void mcp_call_js(napi_env env, napi_value callback, void *context, void *data) {
    static const char *const kinds[] = {"open", "request", "requestToolStream", "notify", "close", "abort"};
    mcp_dispatch_t *dispatch = context;
    mcp_message_t *message = data;
    napi_value receiver, args[7], ignored;
    bool ready = env && napi_get_undefined(env, &receiver) == napi_ok &&
        napi_create_string_utf8(env, kinds[message->kind], NAPI_AUTO_LENGTH, &args[0]) == napi_ok &&
        napi_create_bigint_uint64(env, message->id, &args[1]) == napi_ok;
    if (message->kind == MCP_CLOSE || message->kind == MCP_ABORT) {
        if (env && message->keep_alive) {
            mutex_lock(&dispatch->mutex);
            ref_locked(env, &dispatch->tsfn, false);
            mutex_unlock(&dispatch->mutex);
        }
        if (ready && napi_call_function(env, receiver, callback, 2, args, NULL) != napi_ok)
            napi_get_and_clear_last_exception(env, &ignored);
        free(message);
        return;
    }
    mcp_call_t *call = data;
    uint32_t failure = mcp_failure(message->kind);
    if (!ready || pending_finished(&call->pending) ||
        napi_create_external(env, call, mcp_call_finalize, NULL, &args[2]) != napi_ok) {
        mcp_abort_runtime_if_terminating(env, dispatch);
        pending_finish(&call->pending, failure, (owned_t){0});
        mcp_call_release(call);
        return;
    }
    if (message->kind == MCP_OPEN) {
        ready = napi_create_uint32(env, call->purpose, &args[4]) == napi_ok &&
                napi_create_uint32(env, call->era, &args[5]) == napi_ok;
    } else {
        args[5] = make_string(env, &call->request);
        free(call->request.ptr);
        call->request.ptr = NULL;
        ready = args[5] && napi_create_bigint_uint64(env, call->connection_id, &args[4]) == napi_ok;
    }
    if (!ready || napi_create_uint32(env, call->timeout_ms, &args[3]) != napi_ok ||
        napi_create_bigint_uint64(env, call->max_bytes, &args[6]) != napi_ok ||
        napi_call_function(env, receiver, callback, 7, args, NULL) != napi_ok) {
        mcp_abort_runtime_if_terminating(env, dispatch);
        pending_finish(&call->pending, failure, (owned_t){0});
    }
}

static void mcp_send_notice(mcp_dispatch_t *dispatch, mcp_message_t *message) {
    mutex_lock(&dispatch->mutex);
    message->keep_alive = mcp_js_env && ref_locked(mcp_js_env, &dispatch->tsfn, true);
    if (dispatch_locked(&dispatch->tsfn, message) != napi_ok) {
        if (message->keep_alive) ref_locked(mcp_js_env, &dispatch->tsfn, false);
        free(message);
    }
    mutex_unlock(&dispatch->mutex);
}

static uint32_t mcp_invoke(mcp_dispatch_t *dispatch, mcp_kind_t kind, mcp_message_t *connection,
                           uint32_t purpose, uint32_t era, metask_agentcore_bytes_view_v1 request,
                           uint32_t timeout_ms, const metask_agentcore_mcp_cancellation_v1 *cancel,
                           metask_agentcore_mcp_response_v1 *response, const metask_agentcore_host_result_sink_v1 *sink) {
    static atomic_uint_fast64_t next_id = 1;
    mcp_call_t *call = calloc(1, sizeof(*call));
    if (!call) return mcp_failure(kind);
    call->message = (mcp_message_t){.kind = kind, .id = atomic_fetch_add(&next_id, 1)};
    call->timeout_ms = timeout_ms;
    call->deadline = monotonic_ms() + timeout_ms;
    call->purpose = purpose;
    call->era = era;
    if (kind == MCP_OPEN) *connection = (mcp_message_t){.kind = MCP_CLOSE, .id = call->message.id};
    call->connection_id = connection->id;
    call->request = copy_bytes(request.ptr, request.len);
    call->sink = sink;
    call->max_bytes = sink ? sink->max_bytes : 0;
    pending_t *pending = &call->pending;
    pending_init(pending);
    atomic_init(&call->refs, 2);
    mutex_lock(&dispatch->mutex);
    bool sent = call->request.len == request.len && dispatch_locked(&dispatch->tsfn, call) == napi_ok;
    if (sent) {
        call->next = dispatch->calls;
        dispatch->calls = call;
    }
    mutex_unlock(&dispatch->mutex);
    if (!sent) {
        mcp_call_release(call);
        mcp_call_release(call);
        return mcp_failure(kind);
    }
    bool send_abort = false;
    mutex_lock(&pending->mutex);
    while (!pending->done) {
        uint64_t now = monotonic_ms();
        bool cancelled = cancel && cancel->is_cancelled(cancel->ctx);
        if (cancelled || now >= call->deadline) {
            pending->done = 1;
            if (kind == MCP_OPEN) pending->status = METASK_AGENTCORE_MCP_OPEN_TIMEOUT;
            else {
                pending->status = kind == MCP_NOTIFY ? METASK_AGENTCORE_MCP_NOTIFY_FAILED :
                    cancelled ? METASK_AGENTCORE_MCP_EXCHANGE_CANCELLED : METASK_AGENTCORE_MCP_EXCHANGE_TIMEOUT;
                send_abort = true;
            }
            break;
        }
        uint32_t remaining = (uint32_t)(call->deadline - now);
        cond_wait_ms(&pending->cond, &pending->mutex, remaining < 10 ? remaining : 10);
    }
    call->sink = NULL;
    uint32_t status = pending->status;
    if (response && status == METASK_AGENTCORE_MCP_EXCHANGE_RESPONSE) {
        response->http_status = call->http_status;
        response->body.ptr = pending->result.ptr;
        response->body.len = pending->result.len;
        pending->result.ptr = NULL;
    }
    mutex_unlock(&pending->mutex);
    mutex_lock(&dispatch->mutex);
    mcp_call_t **link = &dispatch->calls;
    while (*link && *link != call) link = &(*link)->next;
    if (*link == call) *link = call->next;
    mutex_unlock(&dispatch->mutex);
    if (send_abort) {
        mcp_message_t *abort = malloc(sizeof(*abort));
        if (abort) {
            *abort = (mcp_message_t){.kind = MCP_ABORT, .id = call->message.id};
            mcp_send_notice(dispatch, abort);
        }
    }
    mcp_call_release(call);
    return status;
}

static uint32_t mcp_open(void *ctx, uint32_t purpose, uint32_t era, uint32_t timeout, void **out) {
    mcp_message_t *connection = malloc(sizeof(*connection));
    if (!connection) return METASK_AGENTCORE_MCP_OPEN_FATAL;
    uint32_t status = mcp_invoke(ctx, MCP_OPEN, connection, purpose, era, (metask_agentcore_bytes_view_v1){0},
                                 timeout, NULL, NULL, NULL);
    if (status == METASK_AGENTCORE_MCP_OPEN_OK) *out = connection;
    else free(connection);
    return status;
}

static uint32_t mcp_request(void *ctx, void *connection, metask_agentcore_bytes_view_v1 request, uint32_t timeout,
                            const metask_agentcore_mcp_cancellation_v1 *cancel, metask_agentcore_mcp_response_v1 *out) {
    return mcp_invoke(ctx, MCP_REQUEST, connection, 0, 0, request, timeout, cancel, out, NULL);
}

static uint32_t mcp_request_tool_stream(void *ctx, void *connection, metask_agentcore_bytes_view_v1 request,
                                        uint32_t timeout, const metask_agentcore_mcp_cancellation_v1 *cancel,
                                        const metask_agentcore_host_result_sink_v1 *sink) {
    return mcp_invoke(ctx, MCP_TOOL, connection, 0, 0, request, timeout, cancel, NULL, sink);
}

static uint32_t mcp_notify(void *ctx, void *connection, metask_agentcore_bytes_view_v1 request, uint32_t timeout,
                           const metask_agentcore_mcp_cancellation_v1 *cancel) {
    return mcp_invoke(ctx, MCP_NOTIFY, connection, 0, 0, request, timeout, cancel, NULL, NULL);
}

static void mcp_close(void *ctx, void *connection) {
    mcp_send_notice(ctx, connection);
}

static void mcp_release_response(void *ctx, void *connection, metask_agentcore_owned_bytes_v1 *body) {
    free(body->ptr);
}

static void mcp_retain(void *ctx) {
    mcp_dispatch_t *dispatch = ctx;
    mutex_lock(&dispatch->mutex);
    dispatch->owners++;
    mutex_unlock(&dispatch->mutex);
}

static void mcp_release(void *ctx) {
    mcp_dispatch_t *dispatch = ctx;
    mutex_lock(&dispatch->mutex);
    if (!--dispatch->owners) {
        dispatch->runtime = NULL;
        release_locked(&dispatch->tsfn, napi_tsfn_release);
        for (mcp_call_t *call = dispatch->calls; call; call = call->next)
            pending_finish(&call->pending, mcp_failure(call->message.kind), (owned_t){0});
    }
    mcp_dispatch_unlock(dispatch);
}

static bool get_byte_view(napi_env env, napi_value value, metask_agentcore_bytes_view_v1 *view) {
    napi_typedarray_type type;
    size_t len;
    void *data;
    if (napi_get_typedarray_info(env, value, &type, &len, &data, NULL, NULL) != napi_ok ||
        type != napi_uint8_array || (len && !data)) return false;
    view->ptr = len ? data : NULL;
    view->len = len;
    return true;
}

static napi_value complete_mcp(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4], result;
    void *data;
    uint32_t status, http_status = 0;
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc < 2 || napi_get_value_external(env, argv[0], &data) != napi_ok ||
        napi_get_value_uint32(env, argv[1], &status) != napi_ok) return NULL;
    mcp_call_t *call = data;
    owned_t body = {0};
    if (call->message.kind == MCP_REQUEST && status == METASK_AGENTCORE_MCP_EXCHANGE_RESPONSE) {
        metask_agentcore_bytes_view_v1 bytes;
        if (argc != 4 || napi_get_value_uint32(env, argv[2], &http_status) != napi_ok ||
            !get_byte_view(env, argv[3], &bytes) || bytes.len > METASK_AGENTCORE_MAX_MCP_FRAME_BYTES_V1 ||
            (body = copy_bytes(bytes.ptr, bytes.len)).len != bytes.len)
            status = METASK_AGENTCORE_MCP_EXCHANGE_FATAL;
    }
    pending_t *pending = &call->pending;
    mutex_lock(&pending->mutex);
    bool accepted = !pending->done && monotonic_ms() < call->deadline;
    if (accepted) {
        call->http_status = http_status;
        pending->status = status;
        pending->result = body;
        pending->done = 1;
    } else free(body.ptr);
    cond_broadcast(&pending->cond);
    mutex_unlock(&pending->mutex);
    napi_get_boolean(env, accepted, &result);
    return result;
}

static napi_value write_mcp(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2], result;
    void *data;
    metask_agentcore_bytes_view_v1 chunk;
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2 || napi_get_value_external(env, argv[0], &data) != napi_ok ||
        !get_byte_view(env, argv[1], &chunk)) return NULL;
    mcp_call_t *call = data;
    uint32_t status = METASK_AGENTCORE_HOST_SINK_CLOSED;
    mutex_lock(&call->pending.mutex);
    if (!call->pending.done && call->sink && monotonic_ms() < call->deadline)
        status = call->sink->write(call->sink->ctx, chunk);
    mutex_unlock(&call->pending.mutex);
    napi_create_uint32(env, status, &result);
    return result;
}

static bool mcp_identity(napi_env env, napi_value object, const char *name, uint8_t out[32]) {
    napi_value value;
    metask_agentcore_bytes_view_v1 bytes;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return false;
    if (!get_byte_view(env, value, &bytes) || bytes.len != 32) {
        char message[96];
        snprintf(message, sizeof(message), "%s must be a 32-byte Uint8Array", name);
        napi_throw_type_error(env, NULL, message);
        return false;
    }
    memcpy(out, bytes.ptr, 32);
    return true;
}

static bool get_owned_view(napi_env env, napi_value object, const char *name, metask_agentcore_bytes_view_v1 *view) {
    owned_t text;
    if (!get_property_string(env, object, name, &text)) return false;
    *view = view_of(&text);
    return true;
}

static bool get_required_u64(napi_env env, napi_value object, const char *name, uint64_t *out) {
    napi_value value;
    return napi_get_named_property(env, object, name, &value) == napi_ok && get_u64(env, value, name, out);
}

static bool mcp_catalog_limits(napi_env env, napi_value config, metask_agentcore_mcp_catalog_limits_v1 *limits) {
    napi_value object;
    if (!get_optional_object(env, config, "mcpCatalogLimits", &object)) return false;
    if (!object) return true;
    limits->struct_size = sizeof(*limits);
    return get_required_u64(env, object, "maxServers", &limits->max_servers) &&
           get_required_u64(env, object, "maxNamespaceBytes", &limits->max_namespace_bytes) &&
           get_required_u64(env, object, "maxIssues", &limits->max_issues);
}

static bool mcp_protocol_limits(napi_env env, napi_value server, metask_agentcore_mcp_server_v1 *out) {
    napi_value object;
    if (!get_optional_object(env, server, "protocolLimits", &object)) return false;
    if (!object) return true;
    metask_agentcore_mcp_protocol_limits_v1 *limits = calloc(1, sizeof(*limits));
    if (!limits) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    out->protocol_limits = limits;
    limits->struct_size = sizeof(*limits);
    return get_required_u64(env, object, "maxFrameBytes", &limits->max_frame_bytes) &&
           get_required_u64(env, object, "maxTools", &limits->max_tools) &&
           get_required_u64(env, object, "maxToolNameBytes", &limits->max_tool_name_bytes) &&
           get_required_u64(env, object, "maxTextBytes", &limits->max_text_bytes) &&
           get_required_u64(env, object, "maxSchemaBytes", &limits->max_schema_bytes) &&
           get_required_u64(env, object, "maxJsonDepth", &limits->max_json_depth) &&
           get_required_u64(env, object, "maxJsonNodes", &limits->max_json_nodes) &&
           get_required_u64(env, object, "maxCursorBytes", &limits->max_cursor_bytes) &&
           get_required_u64(env, object, "maxVersions", &limits->max_versions);
}

static void free_mcp_servers(metask_agentcore_mcp_configuration_v1 *config) {
    for (uint64_t i = 0; i < config->server_count; i++) {
        const metask_agentcore_mcp_server_v1 *server = &config->servers[i];
        if (server->connector.ctx) mcp_release(server->connector.ctx);
        free((void *)server->namespace_.ptr);
        free((void *)server->client_name.ptr);
        free((void *)server->client_version.ptr);
        free((void *)server->protocol_limits);
    }
    free((void *)config->servers);
}

static bool get_mcp_servers(napi_env env, napi_value config, metask_agentcore_mcp_configuration_v1 *out,
                            struct runtime_s *runtime) {
    napi_value array, name;
    uint32_t count;
    if (napi_get_named_property(env, config, "servers", &array) != napi_ok ||
        napi_get_array_length(env, array, &count) != napi_ok) return false;
    out->struct_size = sizeof(*out);
    if (!count) return true;
    metask_agentcore_mcp_server_v1 *servers = calloc(count, sizeof(*servers));
    if (!servers) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    out->servers = servers;
    napi_create_string_utf8(env, "metacodes.mcp", NAPI_AUTO_LENGTH, &name);
    for (uint32_t i = 0; i < count; i++) {
        napi_value spec, callback;
        metask_agentcore_mcp_server_v1 *server = &servers[i];
        out->server_count++;
        server->struct_size = sizeof(*server);
        if (napi_get_element(env, array, i, &spec) != napi_ok ||
            !get_property_u32(env, spec, "transport", &server->transport_code) ||
            !get_property_u32(env, spec, "negotiationPolicy", &server->negotiation_policy_code) ||
            !get_property_u32(env, spec, "timeoutMs", &server->timeout_ms) ||
            !mcp_identity(env, spec, "serverBindingIdentity", server->server_binding_identity) ||
            !mcp_identity(env, spec, "configurationFingerprint", server->configuration_fingerprint) ||
            !get_owned_view(env, spec, "namespace", &server->namespace_) ||
            !get_owned_view(env, spec, "clientName", &server->client_name) ||
            !get_owned_view(env, spec, "clientVersion", &server->client_version) ||
            !mcp_protocol_limits(env, spec, server) ||
            napi_get_named_property(env, spec, "dispatch", &callback) != napi_ok) return false;
        mcp_dispatch_t *dispatch = calloc(1, sizeof(*dispatch));
        if (!dispatch) {
            napi_throw_error(env, NULL, "cannot create the MCP dispatcher");
            return false;
        }
        mutex_init(&dispatch->mutex);
        dispatch->runtime = runtime;
        dispatch->owners = 1;
        if (napi_create_threadsafe_function(env, callback, NULL, name, 0, 1, dispatch,
                mcp_dispatch_finalize, dispatch, mcp_call_js, &dispatch->tsfn) != napi_ok) {
            mutex_destroy(&dispatch->mutex);
            free(dispatch);
            napi_throw_error(env, NULL, "cannot create the MCP dispatcher");
            return false;
        }
        if (napi_add_env_cleanup_hook(env, mcp_cleanup, dispatch) != napi_ok) {
            mcp_release(dispatch);
            napi_throw_error(env, NULL, "cannot register MCP cleanup");
            return false;
        }
        dispatch->cleanup_registered = true;
        ref_locked(env, &dispatch->tsfn, false);
        server->connector = (metask_agentcore_mcp_connector_v1){
            .struct_size = sizeof(server->connector), .ctx = dispatch,
            .open = mcp_open, .request = mcp_request, .request_tool_stream = mcp_request_tool_stream,
            .notify = mcp_notify, .close = mcp_close, .release_response = mcp_release_response,
            .retain_connector = mcp_retain, .release_connector = mcp_release,
        };
    }
    return true;
}

static void free_mcp_selection(metask_agentcore_mcp_selection_v1 *selection) {
    for (uint64_t i = 0; i < selection->selector_count; i++) free((void *)selection->selectors[i].tool_name.ptr);
    free((void *)selection->selectors);
}

static bool get_mcp_selection(napi_env env, napi_value array, metask_agentcore_mcp_selection_v1 *out) {
    napi_valuetype type;
    uint32_t count;
    if (napi_typeof(env, array, &type) != napi_ok) return false;
    if (type == napi_undefined) return true;
    if (napi_get_array_length(env, array, &count) != napi_ok) return false;
    out->struct_size = sizeof(*out);
    if (!count) return true;
    metask_agentcore_mcp_selector_v1 *selectors = calloc(count, sizeof(*selectors));
    if (!selectors) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    out->selectors = selectors;
    for (uint32_t i = 0; i < count; i++) {
        napi_value selector;
        selectors[i].struct_size = sizeof(*selectors);
        if (napi_get_element(env, array, i, &selector) != napi_ok ||
            !mcp_identity(env, selector, "serverBindingIdentity", selectors[i].server_binding_identity) ||
            !get_owned_view(env, selector, "toolName", &selectors[i].tool_name)) return false;
        out->selector_count++;
    }
    return true;
}

/* ---------- Runtime ---------- */

typedef struct {
    struct runtime_s *runtime;
    uint32_t index;
} tool_ctx_t;

typedef struct runtime_s {
    metask_agentcore_runtime *handle;
    napi_threadsafe_function tsfn;
    tool_ctx_t *tool_contexts;
    size_t transfers;
    struct catalog_s *catalogs;
    int destroyed;
    bool worker;
    bool cleanup_registered;
    mutex_t host_mutex;
    cond_t drained;
    unsigned threads;
    host_call_t *host_calls;
    struct session_s *sessions;
} runtime_t;

static void host_calls_unlink(runtime_t *runtime, host_call_t *call) {
    mutex_lock(&runtime->host_mutex);
    if (call->linked) {
        host_call_t **link = &runtime->host_calls;
        while (*link != call) link = &(*link)->next;
        *link = call->next;
        call->linked = 0;
    }
    mutex_unlock(&runtime->host_mutex);
}

static _Thread_local metask_agentcore_session *handler_session = NULL;

static const char *host_session_closing_locked(runtime_t *runtime, metask_agentcore_session *session);

#define CLOSING_NOTICE_DESTROY "{\"background_host_calls_closing\":{\"reason\":\"destroy\"}}"
#define CLOSING_NOTICE_STOP "{\"background_host_calls_closing\":{\"reason\":\"stop_background\"}}"

static int refuse_inside_handler(napi_env env, metask_agentcore_session *session) {
    if (handler_session != session) return 0;
    napi_throw_error(env, "BUSY", "a Host tool handler of this session cannot close it or stop its background jobs");
    return 1;
}

static napi_value write_host(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2], result;
    void *data;
    metask_agentcore_bytes_view_v1 chunk;
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2 || napi_get_value_external(env, argv[0], &data) != napi_ok ||
        !get_byte_view(env, argv[1], &chunk)) {
        napi_throw_type_error(env, NULL, "expected a stream handle and Uint8Array");
        return NULL;
    }
    host_call_t *call = data;
    pending_t *pending = &call->pending;
    uint32_t status = METASK_AGENTCORE_HOST_SINK_CLOSED;
    mutex_lock(&pending->mutex);
    if (!pending->done) {
        call->chunk = &chunk;
        cond_signal(&pending->cond);
        while (call->chunk) cond_wait(&pending->cond, &pending->mutex);
        status = call->write_status;
    }
    mutex_unlock(&pending->mutex);
    napi_create_uint32(env, status, &result);
    return result;
}

static void host_await(host_call_t *call, const metask_agentcore_host_result_sink_v1 *sink) {
    pending_t *pending = &call->pending;
    mutex_lock(&pending->mutex);
    while (!pending->done || call->chunk) {
        if (call->chunk) {
            call->write_status = pending->done || !sink ? METASK_AGENTCORE_HOST_SINK_CLOSED :
                                 sink->write(sink->ctx, *call->chunk);
            call->chunk = NULL;
            cond_signal(&pending->cond);
        } else {
            cond_wait(&pending->cond, &pending->mutex);
        }
    }
    mutex_unlock(&pending->mutex);
}

static uint32_t host_invoke(void *ctx, const metask_agentcore_run_context_v1 *run,
                            metask_agentcore_bytes_view_v1 arguments,
                            const metask_agentcore_host_result_sink_v1 *sink, uint32_t *media,
                            metask_agentcore_owned_bytes_v1 *out) {
    tool_ctx_t *tool = (tool_ctx_t *)ctx;
    runtime_t *runtime = tool->runtime;
    out->ptr = NULL;
    out->len = 0;
    host_call_t *call = host_call_create(run);
    if (call == NULL) return METASK_AGENTCORE_HOST_FAILED;
    if (sink) call->max_bytes = sink->max_bytes;
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (message == NULL) {
        host_call_release(call);
        return METASK_AGENTCORE_HOST_FAILED;
    }
    message->kind = MSG_TOOL;
    message->data = copy_bytes(arguments.ptr, (size_t)arguments.len);
    if (message->data.len != arguments.len) {
        free(message);
        host_call_release(call);
        return METASK_AGENTCORE_HOST_FAILED;
    }
    message->pending = &call->pending;
    message->host_call = call;
    host_call_retain(call);
    message->tool_index = tool->index;
    napi_status sent = napi_closing;
    mutex_lock(&runtime->host_mutex);
    const char *closing = host_session_closing_locked(runtime, run->session);
    if (!closing && runtime->tsfn) {
        call->next = runtime->host_calls;
        runtime->host_calls = call;
        call->linked = 1;
        sent = dispatch_locked(&runtime->tsfn, message);
    }
    mutex_unlock(&runtime->host_mutex);
    if (sent != napi_ok) {
        free(message->data.ptr);
        host_call_release(call);
        free(message);
        const char *reason = closing ? closing : "runtime is closing";
        pending_finish(&call->pending, METASK_AGENTCORE_HOST_FAILED, copy_bytes(reason, strlen(reason)));
    }
    host_await(call, sink);
    host_calls_unlink(runtime, call);
    if (media) *media = call->pending.media;
    out->ptr = call->pending.result.ptr;
    out->len = call->pending.result.len;
    call->pending.result.ptr = NULL;
    call->pending.result.len = 0;
    uint32_t status = call->pending.status;
    host_call_release(call);
    return status;
}

static uint32_t host_execute(void *ctx, const metask_agentcore_run_context_v1 *run,
                             metask_agentcore_bytes_view_v1 arguments,
                             metask_agentcore_owned_bytes_v1 *out) {
    return host_invoke(ctx, run, arguments, NULL, NULL, out);
}

static uint32_t host_execute_stream(void *ctx, const metask_agentcore_run_context_v1 *run,
                                    metask_agentcore_bytes_view_v1 arguments,
                                    const metask_agentcore_host_result_sink_v1 *sink, uint32_t *media,
                                    metask_agentcore_owned_bytes_v1 *detail) {
    return host_invoke(ctx, run, arguments, sink, media, detail);
}

static void host_release(void *ctx, metask_agentcore_owned_bytes_v1 *owned) {
    (void)ctx;
    free(owned->ptr);
    owned->ptr = NULL;
    owned->len = 0;
}

static void runtime_call_js(napi_env env, napi_value callback, void *context, void *data) {
    runtime_t *runtime = (runtime_t *)context;
    message_t *message = (message_t *)data;
    host_call_t *call = message->host_call;
    if (env == NULL) {
        if (message->pending) pending_finish(message->pending, METASK_AGENTCORE_HOST_FAILED, copy_bytes("runtime closed", 14));
        if (call) host_call_release(call);
        free(message->data.ptr);
        free(message);
        return;
    }
    if (pending_finished(message->pending)) {
        host_call_release(call);
        free(message->data.ptr);
        free(message);
        return;
    }
    napi_value argv[8];
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    napi_create_string_utf8(env, call->max_bytes ? "stream" : "tool", NAPI_AUTO_LENGTH, &argv[0]);
    host_call_retain(call);
    if (napi_create_external(env, message->pending, host_call_finalize, call, &argv[1]) != napi_ok) {
        host_call_release(call);
        if (js_env_terminating(env)) runtime_terminate_active_sessions(runtime);
        pending_finish(message->pending, METASK_AGENTCORE_HOST_FAILED, copy_bytes("tool dispatch failed", 20));
        host_call_release(call);
        free(message->data.ptr);
        free(message);
        return;
    }
    napi_create_uint32(env, message->tool_index, &argv[2]);
    argv[3] = make_string(env, &message->data);
    argv[4] = make_string(env, &call->session_id);
    napi_create_bigint_uint64(env, call->run_id, &argv[5]);
    argv[6] = make_string(env, &call->job_id);
    napi_create_bigint_uint64(env, call->max_bytes, &argv[7]);
    metask_agentcore_session *outer = handler_session;
    handler_session = call->session;
    napi_status called = napi_call_function(env, undefined, callback, 8, argv, NULL);
    handler_session = outer;
    if (called != napi_ok) {
        if (js_env_terminating(env)) runtime_terminate_active_sessions(runtime);
        pending_finish(message->pending, METASK_AGENTCORE_HOST_FAILED, copy_bytes("tool dispatch failed", 20));
    }
    host_call_release(call);
    free(message->data.ptr);
    free(message);
}

static void thread_started(runtime_t *runtime) {
    mutex_lock(&runtime->host_mutex);
    runtime->threads++;
    mutex_unlock(&runtime->host_mutex);
}

static void thread_finished(runtime_t *runtime) {
    mutex_lock(&runtime->host_mutex);
    if (!--runtime->threads) cond_signal(&runtime->drained);
    mutex_unlock(&runtime->host_mutex);
}

static void runtime_cleanup(void *data);

static void runtime_finalize(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    runtime_t *runtime = (runtime_t *)data;
    if (!runtime->destroyed) return; /* still referenced by native state; leaked by design */
    cond_destroy(&runtime->drained);
    mutex_destroy(&runtime->host_mutex);
    free(runtime);
}

static runtime_t *get_runtime(napi_env env, napi_value value) {
    void *data = NULL;
    if (napi_get_value_external(env, value, &data) != napi_ok || data == NULL) {
        napi_throw_type_error(env, NULL, "expected a runtime handle");
        return NULL;
    }
    runtime_t *runtime = (runtime_t *)data;
    if (runtime->destroyed) {
        napi_throw_error(env, "INVALID_STATE", "runtime is closed");
        return NULL;
    }
    return runtime;
}

static void free_runtime_settings(metask_agentcore_runtime_settings_v1 *settings) {
    for (uint64_t i = 0; i < settings->model_price_count; i++)
        free((void *)settings->model_prices[i].model.ptr);
    free((void *)settings->model_prices);
    free((void *)settings->kg_service_executable.ptr);
    free((void *)settings->writer_product.ptr);
    free((void *)settings->state_dir.ptr);
    free((void *)settings->sessions_dir.ptr);
    free((void *)settings->log_modules.ptr);
    free((void *)settings->log_file.ptr);
}

static bool get_price(napi_env env, napi_value object, const char *name, double *out) {
    napi_value value;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return false;
    if (napi_get_value_double(env, value, out) == napi_ok) return true;
    napi_throw_type_error(env, NULL, "model prices must be numbers");
    return false;
}

static bool get_model_prices(napi_env env, napi_value object, metask_agentcore_runtime_settings_v1 *settings) {
    napi_value array;
    uint32_t count;
    if (napi_get_named_property(env, object, "modelPrices", &array) != napi_ok ||
        napi_get_array_length(env, array, &count) != napi_ok) return false;
    if (!count) return true;
    metask_agentcore_model_price_v1 *prices = calloc(count, sizeof(*prices));
    if (!prices) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    settings->model_prices = prices;
    settings->model_price_count = count;
    for (uint32_t i = 0; i < count; i++) {
        napi_value entry;
        metask_agentcore_model_price_v1 *price = &prices[i];
        price->struct_size = sizeof(*price);
        if (napi_get_element(env, array, i, &entry) != napi_ok ||
            !get_owned_view(env, entry, "model", &price->model) ||
            !get_price(env, entry, "inputPerMtok", &price->input_per_mtok) ||
            !get_price(env, entry, "outputPerMtok", &price->output_per_mtok) ||
            !get_price(env, entry, "cacheReadPerMtok", &price->cache_read_per_mtok) ||
            !get_price(env, entry, "cacheWritePerMtok", &price->cache_write_per_mtok)) return false;
    }
    return true;
}

static bool get_runtime_settings(napi_env env, napi_value object, metask_agentcore_runtime_settings_v1 *out) {
    out->struct_size = sizeof(*out);
    return get_owned_view(env, object, "stateDir", &out->state_dir) &&
           get_owned_view(env, object, "sessionsDir", &out->sessions_dir) &&
           get_owned_view(env, object, "logModules", &out->log_modules) &&
           get_owned_view(env, object, "logFile", &out->log_file) &&
           get_property_u32(env, object, "logLevelCode", &out->log_level_code) &&
           get_property_u32(env, object, "logStderrCode", &out->log_stderr_code) &&
           get_model_prices(env, object, out) &&
           get_property_u32(env, object, "installLayoutCode", &out->install_layout_code) &&
           get_property_u32(env, object, "signalPolicyCode", &out->signal_policy_code) &&
           get_property_u32(env, object, "telemetryCode", &out->telemetry_code) &&
           get_owned_view(env, object, "kgServiceExecutable", &out->kg_service_executable) &&
           get_owned_view(env, object, "writerProduct", &out->writer_product);
}

typedef struct {
    metask_agentcore_runtime_plugin_config_v1 plugins;
    metask_agentcore_host_tool_v1 *host_tools;
    owned_t *strings;
    size_t count;
} runtime_tools_t;

static void free_runtime_tools(runtime_tools_t *tools) {
    for (uint64_t i = 0; i < tools->plugins.process_plugin_count; i++)
        free((void *)tools->plugins.process_plugins[i].root.ptr);
    free((void *)tools->plugins.process_plugins);
    free((void *)tools->plugins.host_stream_tools);
    free(tools->host_tools);
    for (size_t i = 0; i < tools->count * 3; i++) free(tools->strings[i].ptr);
    free(tools->strings);
}

static bool get_process_plugins(napi_env env, napi_value config, metask_agentcore_runtime_plugin_config_v1 *plugins) {
    napi_value array;
    uint32_t count;
    if (napi_get_named_property(env, config, "processPlugins", &array) != napi_ok ||
        napi_get_array_length(env, array, &count) != napi_ok) return false;
    if (!count) return true;
    metask_agentcore_process_plugin_source_v1 *sources = calloc(count, sizeof(*sources));
    if (!sources) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    plugins->process_plugins = sources;
    plugins->process_plugin_count = count;
    for (uint32_t i = 0; i < count; i++) {
        napi_value spec;
        sources[i].struct_size = sizeof(*sources);
        if (napi_get_element(env, array, i, &spec) != napi_ok ||
            !get_property_u32(env, spec, "layerCode", &sources[i].layer_code) ||
            !get_owned_view(env, spec, "root", &sources[i].root)) return false;
    }
    return true;
}

static bool get_host_tools(napi_env env, napi_value hosts, napi_value streams, runtime_t *runtime,
                           runtime_tools_t *tools, metask_agentcore_runtime_config_v1 *config) {
    uint32_t host_count, stream_count = 0;
    if (napi_get_array_length(env, hosts, &host_count) != napi_ok ||
        (streams && napi_get_array_length(env, streams, &stream_count) != napi_ok)) return false;
    size_t count = (size_t)host_count + stream_count;
    if (!count) return true;
    runtime->tool_contexts = calloc(count, sizeof(tool_ctx_t));
    tools->strings = calloc(count * 3, sizeof(owned_t));
    if (host_count) tools->host_tools = calloc(host_count, sizeof(*tools->host_tools));
    metask_agentcore_host_stream_tool_v1 *stream_tools = stream_count ? calloc(stream_count, sizeof(*stream_tools)) : NULL;
    tools->plugins.host_stream_tools = stream_tools;
    if (!runtime->tool_contexts || !tools->strings || (host_count && !tools->host_tools) || (stream_count && !stream_tools)) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    tools->count = count;
    config->host_tools = tools->host_tools;
    config->host_tool_count = host_count;
    tools->plugins.host_stream_tool_count = stream_count;
    for (size_t i = 0; i < count; i++) {
        bool stream = i >= host_count;
        uint32_t index = (uint32_t)(stream ? i - host_count : i);
        napi_value spec;
        owned_t *strings = &tools->strings[i * 3];
        if (napi_get_element(env, stream ? streams : hosts, index, &spec) != napi_ok ||
            !get_property_string(env, spec, "name", &strings[0]) ||
            !get_property_string(env, spec, "description", &strings[1]) ||
            !get_property_string(env, spec, "schema", &strings[2])) return false;
        tool_ctx_t *ctx = &runtime->tool_contexts[i];
        *ctx = (tool_ctx_t){ .runtime = runtime, .index = index };
        if (stream) {
            stream_tools[index] = (metask_agentcore_host_stream_tool_v1){
                .struct_size = sizeof(*stream_tools), .ctx = ctx, .name = view_of(&strings[0]),
                .description = view_of(&strings[1]), .input_schema_json = view_of(&strings[2]),
                .execute_stream = host_execute_stream, .release_detail = host_release,
            };
        } else {
            tools->host_tools[index] = (metask_agentcore_host_tool_v1){
                .struct_size = sizeof(*tools->host_tools), .ctx = ctx, .name = view_of(&strings[0]),
                .description = view_of(&strings[1]), .input_schema_json = view_of(&strings[2]),
                .execute = host_execute, .release_result = host_release,
            };
        }
    }
    return true;
}

static napi_value runtime_create(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value argv[6];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    bool preview = false;
    if (argc >= 4 && napi_get_value_bool(env, argv[3], &preview) != napi_ok) {
        napi_throw_type_error(env, NULL, "preview must be a boolean");
        return NULL;
    }
    metask_agentcore_runtime_settings_v1 settings = {0};
    if (argc >= 5) {
        napi_valuetype settings_type;
        if (napi_typeof(env, argv[4], &settings_type) != napi_ok) return NULL;
        if (settings_type == napi_object && !get_runtime_settings(env, argv[4], &settings)) {
            free_runtime_settings(&settings);
            return NULL;
        }
    }
    if (g_api == NULL) {
        free_runtime_settings(&settings);
        napi_throw_error(env, "INVALID_STATE", "load() the AgentCore library first");
        return NULL;
    }
    napi_value holder;
    napi_create_object(env, &holder);
    napi_set_named_property(env, holder, "tools", argv[0]);
    string_list_t builtin;
    if (!get_string_list(env, holder, "tools", &builtin)) {
        free_runtime_settings(&settings);
        return NULL;
    }

    runtime_t *runtime = (runtime_t *)calloc(1, sizeof(runtime_t));
    runtime_tools_t tools = {0};
    metask_agentcore_runtime_config_v1 config = {0};
    napi_value streams = NULL, external = NULL;
    metask_agentcore_mcp_configuration_v1 mcp = {0};
    metask_agentcore_mcp_catalog_limits_v1 limits = {0};
    if (runtime == NULL) {
        free_runtime_settings(&settings);
        free_list(&builtin);
        napi_throw_error(env, NULL, "out of memory");
        return NULL;
    }
    mutex_init(&runtime->host_mutex);
    cond_init(&runtime->drained);
    napi_value worker;
    if (argc >= 6 && napi_get_named_property(env, argv[5], "worker", &worker) == napi_ok)
        napi_get_value_bool(env, worker, &runtime->worker);
    napi_value resource_name;
    napi_create_string_utf8(env, "metacodes.runtime", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_threadsafe_function(env, argv[2], NULL, resource_name, 0, 1, NULL, NULL,
                                        runtime, runtime_call_js, &runtime->tsfn) != napi_ok) {
        napi_throw_error(env, NULL, "cannot create the tool dispatcher");
        goto done;
    }
    ref_locked(env, &runtime->tsfn, false);
    if (runtime->worker) {
        if (napi_add_env_cleanup_hook(env, runtime_cleanup, runtime) != napi_ok) {
            napi_throw_error(env, NULL, "cannot register Runtime cleanup");
            goto done;
        }
        runtime->cleanup_registered = true;
    }
    if (argc >= 6 && (!mcp_catalog_limits(env, argv[5], &limits) || !get_mcp_servers(env, argv[5], &mcp, runtime) ||
                      !get_required_u64(env, argv[5], "enableTeams", &config.enable_teams) ||
                      !get_required_u64(env, argv[5], "progressUpdates", &config.progress_updates) ||
                      !get_process_plugins(env, argv[5], &tools.plugins) ||
                      napi_get_named_property(env, argv[5], "hostStreamTools", &streams) != napi_ok)) goto done;
    if (!get_host_tools(env, argv[1], streams, runtime, &tools, &config)) goto done;

    config.struct_size = (uint32_t)sizeof(config);
    config.builtin_tools = builtin.views;
    config.builtin_tool_count = builtin.count;
    config.mcp_servers = mcp.servers;
    config.mcp_server_count = mcp.server_count;
    if (limits.struct_size) config.mcp_catalog_limits = &limits;
    config.preview = preview ? METASK_AGENTCORE_PREVIEW_ALL : 0;
    if (settings.struct_size) config.settings = &settings;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    tools.plugins.struct_size = sizeof(tools.plugins);
    bool has_plugins = tools.plugins.process_plugin_count || tools.plugins.host_stream_tool_count;
    uint32_t status = g_api->runtime->create(&config, has_plugins ? &tools.plugins : NULL, &runtime->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        runtime->handle = NULL;
        throw_status(env, "runtime.create", status, &diagnostic);
        goto done;
    }
    g_api->buffer_release(&diagnostic);
    if (napi_create_external(env, runtime, runtime_finalize, NULL, &external) != napi_ok) {
        metask_agentcore_owned_bytes_v1 destroy_diag = {NULL, 0};
        g_api->runtime->destroy(runtime->handle, &destroy_diag);
        g_api->buffer_release(&destroy_diag);
        runtime->handle = NULL;
        napi_throw_error(env, NULL, "cannot create runtime handle");
        goto done;
    }

done:
    free_runtime_tools(&tools);
    free_mcp_servers(&mcp);
    free_runtime_settings(&settings);
    free_list(&builtin);
    if (!runtime->handle) {
        if (runtime->cleanup_registered) {
            napi_remove_env_cleanup_hook(env, runtime_cleanup, runtime);
            runtime->cleanup_registered = false;
        }
        release_locked(&runtime->tsfn, napi_tsfn_abort);
        free(runtime->tool_contexts);
        cond_destroy(&runtime->drained);
        mutex_destroy(&runtime->host_mutex);
        free(runtime);
    }
    return external;
}

static void attach_refusal(napi_env env, const metask_agentcore_owned_bytes_v1 *refusal) {
    napi_value error, global, json, parse, text, parsed;
    if (refusal->ptr == NULL || refusal->len == 0) return;
    if (napi_get_and_clear_last_exception(env, &error) != napi_ok) return;
    if (napi_get_global(env, &global) == napi_ok &&
        napi_get_named_property(env, global, "JSON", &json) == napi_ok &&
        napi_get_named_property(env, json, "parse", &parse) == napi_ok &&
        napi_create_string_utf8(env, (const char *)refusal->ptr, (size_t)refusal->len, &text) == napi_ok &&
        napi_call_function(env, json, parse, 1, &text, &parsed) == napi_ok) {
        napi_set_named_property(env, error, "refusal", parsed);
    } else {
        napi_value ignored;
        napi_get_and_clear_last_exception(env, &ignored);
    }
    napi_throw(env, error);
}

static napi_value json_output(napi_env env, const char *operation, uint32_t status,
                              metask_agentcore_owned_bytes_v1 *output,
                              metask_agentcore_owned_bytes_v1 *diagnostic) {
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, operation, status, diagnostic);
        attach_refusal(env, output);
        g_api->buffer_release(output);
        return NULL;
    }
    g_api->buffer_release(diagnostic);
    napi_value value;
    napi_create_string_utf8(env, output->ptr ? (const char *)output->ptr : "", (size_t)output->len, &value);
    g_api->buffer_release(output);
    return value;
}

static napi_value runtime_json(
    napi_env env,
    napi_callback_info info,
    const char *operation,
    metask_agentcore_json_request_fn_v1 fn
) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "runtime and request are required"); return NULL; }
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (runtime == NULL) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = fn(runtime->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, operation, status, &output, &diagnostic);
}

static napi_value runtime_transcript_list_sessions(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.list_sessions", g_api->transcript->list_sessions);
}

static napi_value runtime_transcript_read_messages(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.read_messages", g_api->transcript->read_messages);
}

static napi_value runtime_transcript_resolve_session_id(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.resolve_session_id", g_api->transcript->resolve_session_id);
}

static napi_value runtime_transcript_rename_session(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.rename_session", g_api->transcript->rename_session);
}

static napi_value runtime_transcript_set_archived(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.set_archived", g_api->transcript->set_archived);
}

static napi_value runtime_transcript_migrate_sessions(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.migrate_sessions", g_api->transcript->migrate_sessions);
}

static napi_value runtime_transcript_session_occupancy(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.session_occupancy", g_api->transcript->session_occupancy);
}

static napi_value runtime_transcript_delete_session(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.delete_session", g_api->transcript->delete_session);
}

static napi_value runtime_transcript_request_handoff(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "transcript.request_handoff", g_api->transcript->request_handoff);
}

static napi_value runtime_describe_directories(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "runtime.describe_directories", g_api->runtime->describe_directories);
}

static napi_value runtime_connect_configured(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "runtime and request are required"); return NULL; }
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (runtime == NULL) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->mcp->connect_configured(runtime->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, "mcp.connect_configured", status, &output, &diagnostic);
}

static napi_value runtime_describe_mcp(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 1) { napi_throw_type_error(env, NULL, "runtime is required"); return NULL; }
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (runtime == NULL) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->mcp->describe(runtime->handle, &output, &diagnostic);
    return json_output(env, "mcp.describe", status, &output, &diagnostic);
}

typedef struct catalog_s {
    runtime_t *runtime;
    metask_agentcore_skill_catalog *handle;
    struct catalog_s *next;
} catalog_t;

static const napi_type_tag catalog_tag = {0x7087ac81de954cc2ULL, 0xb250569ef9270383ULL};

static catalog_t *get_catalog(napi_env env, napi_value value) {
    bool tagged = false;
    void *data = NULL;
    if (napi_check_object_type_tag(env, value, &catalog_tag, &tagged) != napi_ok || !tagged ||
        napi_unwrap(env, value, &data) != napi_ok || !data) {
        napi_throw_type_error(env, NULL, "expected a Skill catalog handle");
        return NULL;
    }
    catalog_t *catalog = data;
    if (!catalog->handle) {
        napi_throw_error(env, "INVALID_STATE", "Skill catalog is released");
        return NULL;
    }
    return catalog;
}

static bool get_optional_catalog(napi_env env, napi_value value, metask_agentcore_skill_catalog **out) {
    napi_valuetype type;
    if (napi_typeof(env, value, &type) != napi_ok) return false;
    if (type == napi_undefined) return true;
    catalog_t *catalog = get_catalog(env, value);
    if (!catalog) return false;
    *out = catalog->handle;
    return true;
}

static bool release_catalog(napi_env env, catalog_t *catalog) {
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->skill->release_catalog(catalog->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK && env) {
        throw_status(env, "skill.release_catalog", status, &diagnostic);
        return false;
    }
    g_api->buffer_release(&diagnostic);
    catalog_t **link = &catalog->runtime->catalogs;
    while (*link != catalog) link = &(*link)->next;
    *link = catalog->next;
    catalog->handle = NULL;
    catalog->runtime = NULL;
    return true;
}

static void catalog_finalize(napi_env env, void *data, void *hint) {
    catalog_t *catalog = data;
    if (catalog->handle) release_catalog(NULL, catalog);
    free(catalog);
}

static napi_value skill_release_catalog(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (!runtime) return NULL;
    catalog_t *catalog = get_catalog(env, argv[1]);
    if (!catalog) return NULL;
    if (catalog->runtime != runtime) {
        napi_throw_type_error(env, NULL, "Skill catalog belongs to another Runtime");
        return NULL;
    }
    release_catalog(env, catalog);
    return NULL;
}

static napi_value skill_set_overrides(napi_env env, napi_callback_info info) {
    return runtime_json(env, info, "skill.set_overrides", g_api->skill->set_overrides);
}

static runtime_t *runtime_for_close(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (runtime == NULL) return NULL;
    if (runtime->transfers) {
        throw_status(env, "runtime.destroy", METASK_AGENTCORE_STATUS_BUSY, NULL);
        return NULL;
    }
    return runtime;
}

static napi_value runtime_check_close(napi_env env, napi_callback_info info) {
    runtime_for_close(env, info);
    return NULL;
}

static void runtime_release(napi_env env, runtime_t *runtime) {
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    while (runtime->catalogs) {
        if (!release_catalog(env, runtime->catalogs)) return;
    }
    uint32_t status = g_api->runtime->destroy(runtime->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK && env) {
        throw_status(env, "runtime.destroy", status, &diagnostic);
        return;
    }
    g_api->buffer_release(&diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) return;
    runtime->destroyed = 1;
    runtime->handle = NULL;
    if (env && runtime->cleanup_registered) {
        napi_remove_env_cleanup_hook(env, runtime_cleanup, runtime);
        runtime->cleanup_registered = false;
    }
    mutex_lock(&runtime->host_mutex);
    release_locked(&runtime->tsfn, napi_tsfn_release);
    while (runtime->threads) cond_wait(&runtime->drained, &runtime->host_mutex);
    mutex_unlock(&runtime->host_mutex);
    free(runtime->tool_contexts);
    runtime->tool_contexts = NULL;
}

static napi_value runtime_destroy(napi_env env, napi_callback_info info) {
    runtime_t *runtime = runtime_for_close(env, info);
    if (runtime) runtime_release(env, runtime);
    return NULL;
}

/* ---------- Session ---------- */

typedef struct {
    metask_agentcore_run_input_part_v1 *parts;
    owned_t *payloads;
    uint32_t count;
} input_parts_t;

static void free_input_parts(input_parts_t *input) {
    if (input->payloads != NULL) for (uint32_t i = 0; i < input->count * 3; ++i) free(input->payloads[i].ptr);
    free(input->payloads);
    free(input->parts);
    memset(input, 0, sizeof(*input));
}

static int get_input_parts(napi_env env, napi_value value, input_parts_t *out) {
    memset(out, 0, sizeof(*out));
    bool is_array = false;
    uint32_t count = 0;
    if (napi_is_array(env, value, &is_array) != napi_ok || !is_array ||
        napi_get_array_length(env, value, &count) != napi_ok || count == 0 ||
        count > METASK_AGENTCORE_MAX_RUN_INPUT_PARTS_V1) {
        napi_throw_type_error(env, NULL, "input must be text or 1..64 ordered parts");
        return 0;
    }
    out->parts = (metask_agentcore_run_input_part_v1 *)calloc(count, sizeof(*out->parts));
    out->payloads = (owned_t *)calloc(count * 3, sizeof(*out->payloads));
    out->count = count;
    if (out->parts == NULL || out->payloads == NULL) {
        napi_throw_error(env, NULL, "out of memory");
        free_input_parts(out);
        return 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        napi_value part;
        if (napi_get_element(env, value, i, &part) != napi_ok ||
            !get_property_u32(env, part, "kindCode", &out->parts[i].kind_code) ||
            !get_property_string(env, part, "text", &out->payloads[i * 3]) ||
            !get_property_string(env, part, "mediaType", &out->payloads[i * 3 + 1]) ||
            !get_property_string(env, part, "data", &out->payloads[i * 3 + 2])) {
            free_input_parts(out);
            return 0;
        }
        out->parts[i].struct_size = (uint32_t)sizeof(*out->parts);
        out->parts[i].text = view_of(&out->payloads[i * 3]);
        out->parts[i].media_type = view_of(&out->payloads[i * 3 + 1]);
        out->parts[i].data = view_of(&out->payloads[i * 3 + 2]);
    }
    return 1;
}

typedef struct {
    metask_agentcore_context_block_v1 *blocks;
    owned_t *strings;
    uint32_t count;
} context_blocks_t;

static void free_context_blocks(context_blocks_t *context) {
    if (context->strings != NULL) for (uint32_t i = 0; i < context->count * 2; ++i) free(context->strings[i].ptr);
    free(context->strings);
    free(context->blocks);
    memset(context, 0, sizeof(*context));
}

static int get_context_blocks(napi_env env, napi_value value, context_blocks_t *out) {
    memset(out, 0, sizeof(*out));
    uint32_t count = 0;
    if (napi_get_array_length(env, value, &count) != napi_ok || count > METASK_AGENTCORE_MAX_CONTEXT_BLOCKS_V1) {
        napi_throw_range_error(env, NULL, "contextBlocks must be an array of at most 32 blocks");
        return 0;
    }
    if (count == 0) return 1;
    out->blocks = (metask_agentcore_context_block_v1 *)calloc(count, sizeof(*out->blocks));
    out->strings = (owned_t *)calloc(count * 2, sizeof(*out->strings));
    out->count = count;
    if (out->blocks == NULL || out->strings == NULL) {
        napi_throw_error(env, NULL, "out of memory");
        free_context_blocks(out);
        return 0;
    }
    for (uint32_t i = 0; i < count; ++i) {
        napi_value block;
        if (napi_get_element(env, value, i, &block) != napi_ok ||
            !get_property_string(env, block, "label", &out->strings[i * 2]) ||
            !get_property_string(env, block, "text", &out->strings[i * 2 + 1])) {
            free_context_blocks(out);
            return 0;
        }
        out->blocks[i].struct_size = (uint32_t)sizeof(*out->blocks);
        out->blocks[i].label = view_of(&out->strings[i * 2]);
        out->blocks[i].text = view_of(&out->strings[i * 2 + 1]);
    }
    return 1;
}

typedef struct {
    owned_t text;
    owned_t skill_id, catalog_revision, arguments_json;
    input_parts_t parts;
    context_blocks_t context;
} run_payload_t;

static void free_run_payload(run_payload_t *payload) {
    free(payload->text.ptr);
    free(payload->skill_id.ptr);
    free(payload->catalog_revision.ptr);
    free(payload->arguments_json.ptr);
    free_input_parts(&payload->parts);
    free_context_blocks(&payload->context);
    memset(payload, 0, sizeof(*payload));
}

typedef struct session_s {
    metask_agentcore_session *handle;
    struct runtime_s *runtime;
    napi_threadsafe_function tsfn;
    session_call_t *calls;
    bool cleanup_registered;
    uint64_t compact_id;
    int destroyed;
    int running;
    uint64_t run_id;
    run_payload_t payload;
    uint32_t max_turns;
    uint32_t stream_retry_budget;
    uint32_t time_context_code;
    int32_t utc_offset_minutes;
    uint32_t input_kind;
    metask_agentcore_run_constraints_v1 *constraints;
    atomic_uint constraint_owners;
    int lifecycle_active;
    atomic_uint abort_reason;
    atomic_ullong abort_run_id;
    atomic_ullong abort_sent_run_id;
    atomic_ullong abort_compact_id;
    atomic_ullong abort_compact_sent_id;
    atomic_ullong compact_in_kernel_id;
    atomic_bool env_terminating;
    int hold_run_thread;
    uint64_t held_admitted_run_id;
    struct session_s *next_registered;
    int closing_reason;
} session_t;

static void session_abort_run(session_t *session, uint64_t id) {
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->session->abort(session->handle, id, atomic_load(&session->abort_reason), &diagnostic);
    g_api->buffer_release(&diagnostic);
    if (status == METASK_AGENTCORE_STATUS_OK || status == METASK_AGENTCORE_STATUS_TOO_LATE)
        atomic_store(&session->abort_sent_run_id, id);
}

static void session_try_abort_compact(session_t *session, uint64_t cid) {
    if (!cid || session->destroyed || !session->handle) return;
    if (atomic_load(&session->abort_compact_sent_id) == cid) return;
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->session_control->abort_compact(session->handle, cid, &diagnostic);
    g_api->buffer_release(&diagnostic);
    if (status == METASK_AGENTCORE_STATUS_OK ||
        status == METASK_AGENTCORE_STATUS_TOO_LATE ||
        status == METASK_AGENTCORE_STATUS_STALE_COMPACT) {
        atomic_store(&session->abort_compact_sent_id, cid);
    }
}

static void session_terminate_active(session_t *session) {
    atomic_store(&session->env_terminating, true);
    if (session->destroyed || !session->handle) return;
    if (session->compact_id) {
        uint64_t cid = session->compact_id;
        atomic_store(&session->abort_compact_id, cid);
        session_try_abort_compact(session, cid);
    } else if (session->running && !session->lifecycle_active && session->run_id) {
        atomic_store(&session->abort_run_id, session->run_id);
        session_abort_run(session, session->run_id);
    }
}

static void runtime_terminate_active_sessions(runtime_t *runtime) {
    if (!runtime || runtime->destroyed) return;
    mutex_lock(&runtime->host_mutex);
    session_t *session = runtime->sessions;
    mutex_unlock(&runtime->host_mutex);
    while (session) {
        session_terminate_active(session);
        mutex_lock(&runtime->host_mutex);
        session = session->next_registered;
        mutex_unlock(&runtime->host_mutex);
    }
}

static void session_cleanup(void *data) {
    session_t *session = data;
    session->cleanup_registered = false;
    session_terminate_active(session);
    mutex_lock(&session->runtime->host_mutex);
    release_locked(&session->tsfn, napi_tsfn_abort);
    for (session_call_t *call = session->calls; call; call = call->next)
        pending_finish(&call->pending, call->failure, (owned_t){0});
    mutex_unlock(&session->runtime->host_mutex);
}

static void session_release_dispatch(napi_env env, session_t *session, napi_threadsafe_function_release_mode mode) {
    if (session->cleanup_registered) napi_remove_env_cleanup_hook(env, session_cleanup, session);
    mutex_lock(&session->runtime->host_mutex);
    release_locked(&session->tsfn, mode);
    mutex_unlock(&session->runtime->host_mutex);
}

static napi_status session_send(session_t *session, message_t *message) {
    mutex_lock(&session->runtime->host_mutex);
    if (message->pending) {
        session_call_t *call = (session_call_t *)message->pending;
        call->next = session->calls;
        session->calls = call;
    }
    napi_status status = dispatch_locked(&session->tsfn, message);
    mutex_unlock(&session->runtime->host_mutex);
    if (status != napi_ok) {
        free(message->data.ptr);
        free(message);
    }
    return status;
}

static uint32_t session_wait(session_t *session, message_t *message, uint32_t failure,
                             metask_agentcore_owned_bytes_v1 *out) {
    session_call_t *call = calloc(1, sizeof(*call));
    if (!call) {
        free(message->data.ptr);
        free(message);
        return failure;
    }
    pending_t *pending = &call->pending;
    pending_init(pending);
    call->failure = failure;
    atomic_init(&call->refs, 2);
    message->pending = pending;
    mutex_t *mutex = &session->runtime->host_mutex;
    if (session_send(session, message) != napi_ok) {
        pending_finish(pending, failure, (owned_t){0});
        session_call_release(call);
    }
    mutex_lock(&pending->mutex);
    while (!pending->done) cond_wait(&pending->cond, &pending->mutex);
    mutex_unlock(&pending->mutex);
    mutex_lock(mutex);
    session_call_t **link = &session->calls;
    while (*link != call) link = &(*link)->next;
    *link = call->next;
    mutex_unlock(mutex);
    if (out) {
        out->ptr = pending->result.ptr;
        out->len = pending->result.len;
        pending->result.ptr = NULL;
    }
    uint32_t status = pending->status;
    session_call_release(call);
    return status;
}

static const char *host_session_closing_locked(runtime_t *runtime, metask_agentcore_session *session) {
    for (session_t *candidate = runtime->sessions; candidate != NULL; candidate = candidate->next_registered) {
        if (candidate->handle != session) continue;
        if (candidate->closing_reason == 1) return "session closing";
        if (candidate->closing_reason == 2) return "background jobs stopped";
        return NULL;
    }
    return NULL;
}

static void session_register(runtime_t *runtime, session_t *session) {
    mutex_lock(&runtime->host_mutex);
    session->next_registered = runtime->sessions;
    runtime->sessions = session;
    mutex_unlock(&runtime->host_mutex);
}

static void session_unregister(runtime_t *runtime, session_t *session) {
    mutex_lock(&runtime->host_mutex);
    session_t **link = &runtime->sessions;
    while (*link != NULL && *link != session) link = &(*link)->next_registered;
    if (*link == session) *link = session->next_registered;
    session->next_registered = NULL;
    mutex_unlock(&runtime->host_mutex);
}

static bool runtime_has_pending_compact_abort_locked(runtime_t *runtime) {
    for (session_t *s = runtime->sessions; s != NULL; s = s->next_registered) {
        uint64_t cid = atomic_load(&s->compact_in_kernel_id);
        if (cid != 0 &&
            atomic_load(&s->abort_compact_id) == cid &&
            atomic_load(&s->abort_compact_sent_id) != cid) {
            return true;
        }
    }
    return false;
}

static void runtime_retry_pending_compact_aborts(runtime_t *runtime) {
    mutex_lock(&runtime->host_mutex);
    session_t *s = runtime->sessions;
    mutex_unlock(&runtime->host_mutex);
    while (s != NULL) {
        uint64_t cid = atomic_load(&s->compact_in_kernel_id);
        if (cid != 0 &&
            atomic_load(&s->abort_compact_id) == cid &&
            atomic_load(&s->abort_compact_sent_id) != cid) {
            session_try_abort_compact(s, cid);
        }
        mutex_lock(&runtime->host_mutex);
        s = s->next_registered;
        mutex_unlock(&runtime->host_mutex);
    }
}

static void runtime_cleanup(void *data) {
    runtime_t *runtime = data;
    runtime->cleanup_registered = false;
    runtime_terminate_active_sessions(runtime);
    mutex_lock(&runtime->host_mutex);
    release_locked(&runtime->tsfn, napi_tsfn_abort);
    for (host_call_t *call = runtime->host_calls; call; call = call->next)
        pending_finish(&call->pending, METASK_AGENTCORE_HOST_FAILED, (owned_t){0});
    while (runtime->threads) {
        if (!runtime_has_pending_compact_abort_locked(runtime)) {
            cond_wait(&runtime->drained, &runtime->host_mutex);
            continue;
        }
        cond_wait_ms(&runtime->drained, &runtime->host_mutex, 2);
        if (!runtime->threads) break;
        mutex_unlock(&runtime->host_mutex);
        runtime_retry_pending_compact_aborts(runtime);
        mutex_lock(&runtime->host_mutex);
    }
    mutex_unlock(&runtime->host_mutex);

    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    session_t *next;
    for (session_t *session = runtime->sessions; session; session = next) {
        next = session->next_registered;
        if (session->lifecycle_active) continue;
        uint32_t status = g_api->session->destroy(session->handle, &diagnostic);
        g_api->buffer_release(&diagnostic);
        if (status != METASK_AGENTCORE_STATUS_OK) continue;
        session_unregister(runtime, session);
        session->destroyed = 1;
        session->handle = NULL;
    }
    if (!runtime->sessions) runtime_release(NULL, runtime);
}

static void session_set_closing(runtime_t *runtime, session_t *session, int reason) {
    mutex_lock(&runtime->host_mutex);
    session->closing_reason = reason;
    mutex_unlock(&runtime->host_mutex);
}

static void session_closing_notice(session_t *session, int reason) {
    runtime_t *runtime = session->runtime;
    const char *text = reason == 1 ? "session closing" : "background jobs stopped";
    mutex_lock(&runtime->host_mutex);
    session->closing_reason = reason;
    for (host_call_t *call = runtime->host_calls; call != NULL; call = call->next) {
        if (call->session == session->handle) pending_finish(&call->pending, METASK_AGENTCORE_HOST_FAILED, copy_bytes(text, strlen(text)));
    }
    mutex_unlock(&runtime->host_mutex);
}

typedef struct {
    session_t *session;
    uint64_t id;
    atomic_uint refs;
    message_t *release_message;
} constraint_context_t;

static uint32_t constraint_retain(void *raw) {
    constraint_context_t *ctx = (constraint_context_t *)raw;
    atomic_fetch_add(&ctx->refs, 1);
    atomic_fetch_add(&ctx->session->constraint_owners, 1);
    return METASK_AGENTCORE_STATUS_OK;
}

static void constraint_drop(constraint_context_t *ctx) {
    if (atomic_fetch_sub(&ctx->refs, 1) != 1) return;
    message_t *message = ctx->release_message;
    if (message) {
        message->kind = MSG_CONSTRAINT_RELEASE;
        message->constraint_id = ctx->id;
        session_send(ctx->session, message);
    }
    free(ctx);
}

static void constraint_release(void *raw) {
    constraint_context_t *ctx = (constraint_context_t *)raw;
    atomic_fetch_sub(&ctx->session->constraint_owners, 1);
    constraint_drop(ctx);
}

static uint32_t constraint_request(void *raw, const metask_agentcore_run_context_v1 *run, const metask_agentcore_request_bound_v1 *bound) {
    constraint_context_t *ctx = (constraint_context_t *)raw;
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (!message || !run || !bound) { free(message); return 2; }
    message->data = copy_bytes(run->session_id.ptr, (size_t)run->session_id.len);
    if (!message->data.ptr && run->session_id.len) { free(message); return 2; }
    message->kind = MSG_REQUEST_GATE;
    message->constraint_id = ctx->id;
    message->run_id = run->run_id;
    message->max_input_tokens = bound->max_input_tokens;
    message->max_output_tokens = bound->max_output_tokens;
    return session_wait(ctx->session, message, 2, NULL);
}

static uint32_t session_pending_input(void *ctx, const metask_agentcore_run_context_v1 *run) {
    if (run == NULL) return 2;
    session_t *session = (session_t *)ctx;
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (message == NULL) return 2;
    message->data = copy_bytes(run->session_id.ptr, (size_t)run->session_id.len);
    if (message->data.ptr == NULL && run->session_id.len != 0) {
        free(message);
        return 2;
    }
    message->kind = MSG_PENDING_INPUT;
    message->run_id = run->run_id;
    return session_wait(session, message, 2, NULL);
}

static void run_thread_hold(session_t *session, uint32_t stage) {
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (message == NULL) return;
    message->kind = MSG_RUN_THREAD_HOLD;
    message->status = stage;
    session_wait(session, message, 2, NULL);
}

static uint32_t session_on_event(void *ctx, const metask_agentcore_run_context_v1 *run,
                                 metask_agentcore_bytes_view_v1 event_json) {
    session_t *session = (session_t *)ctx;
    if (run == NULL && event_json.len == sizeof(CLOSING_NOTICE_DESTROY) - 1 &&
        memcmp(event_json.ptr, CLOSING_NOTICE_DESTROY, event_json.len) == 0) {
        session_closing_notice(session, 1);
        return METASK_AGENTCORE_EVENT_CONTINUE;
    }
    if (run == NULL && event_json.len == sizeof(CLOSING_NOTICE_STOP) - 1 &&
        memcmp(event_json.ptr, CLOSING_NOTICE_STOP, event_json.len) == 0) {
        session_closing_notice(session, 2);
        return METASK_AGENTCORE_EVENT_CONTINUE;
    }
    if (session->hold_run_thread && run != NULL && run->session == session->handle &&
        run->run_id == session->run_id && session->held_admitted_run_id != run->run_id) {
        session->held_admitted_run_id = run->run_id;
        run_thread_hold(session, 3);
    }
    if (run != NULL && run->session == session->handle && run->run_id != 0 &&
        atomic_load(&session->abort_run_id) == run->run_id &&
        atomic_exchange(&session->abort_sent_run_id, run->run_id) != run->run_id) {
        session_abort_run(session, run->run_id);
    }
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (message == NULL) return METASK_AGENTCORE_EVENT_CONTINUE; /* observation only */
    message->kind = MSG_EVENT;
    message->is_run_event = run != NULL;
    message->data = copy_bytes(event_json.ptr, (size_t)event_json.len);
    if (session_send(session, message) == napi_closing && run && run->session == session->handle &&
        run->run_id && atomic_load(&session->abort_sent_run_id) != run->run_id)
        session_abort_run(session, run->run_id);
    return METASK_AGENTCORE_EVENT_CONTINUE;
}

static uint32_t session_on_ui_request(void *ctx, const metask_agentcore_run_context_v1 *run,
                                      metask_agentcore_bytes_view_v1 request_json,
                                      metask_agentcore_owned_bytes_v1 *out) {
    (void)run;
    session_t *session = (session_t *)ctx;
    out->ptr = NULL;
    out->len = 0;
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    if (message == NULL) return METASK_AGENTCORE_UI_UNAVAILABLE;
    message->kind = MSG_UI;
    message->data = copy_bytes(request_json.ptr, (size_t)request_json.len);
    return session_wait(session, message, METASK_AGENTCORE_UI_UNAVAILABLE, out);
}

static void session_release_response(void *ctx, metask_agentcore_owned_bytes_v1 *owned) {
    (void)ctx;
    free(owned->ptr);
    owned->ptr = NULL;
    owned->len = 0;
}

static void session_ref_dispatch(napi_env env, session_t *session, bool ref) {
    mutex_lock(&session->runtime->host_mutex);
    ref_locked(env, &session->tsfn, ref);
    mutex_unlock(&session->runtime->host_mutex);
}

static void session_call_js(napi_env env, napi_value callback, void *context, void *data) {
    session_t *session = (session_t *)context;
    message_t *message = (message_t *)data;
    session_call_t *call = (session_call_t *)message->pending;
    napi_value argv[3];
    if (!env || (call && napi_create_external(env, call, session_call_finalize, NULL, &argv[1]) != napi_ok)) {
        if (env && js_env_terminating(env)) session_terminate_active(session);
        if (call) pending_finish(&call->pending, call->failure, (owned_t){0});
        goto done;
    }
    if (call) atomic_fetch_add(&call->refs, 1);
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    size_t argc = 0;
    if (message->kind == MSG_EVENT) {
        napi_create_string_utf8(env, "event", NAPI_AUTO_LENGTH, &argv[0]);
        argv[1] = make_string(env, &message->data);
        napi_get_boolean(env, message->is_run_event, &argv[2]);
        argc = 3;
    } else if (message->kind == MSG_CONSTRAINT_RELEASE) {
        napi_create_string_utf8(env, "constraint_release", NAPI_AUTO_LENGTH, &argv[0]);
        napi_create_double(env, (double)message->constraint_id, &argv[1]);
        argc = 2;
    } else if (message->kind == MSG_REQUEST_GATE) {
        napi_create_string_utf8(env, "request_gate", NAPI_AUTO_LENGTH, &argv[0]);
        napi_create_object(env, &argv[2]);
        napi_value value;
        napi_create_double(env, (double)message->constraint_id, &value);
        napi_set_named_property(env, argv[2], "constraintId", value);
        napi_create_bigint_uint64(env, message->run_id, &value);
        napi_set_named_property(env, argv[2], "runId", value);
        napi_set_named_property(env, argv[2], "sessionId", make_string(env, &message->data));
        napi_create_bigint_uint64(env, message->max_input_tokens, &value);
        napi_set_named_property(env, argv[2], "maxInputTokens", value);
        napi_create_bigint_uint64(env, message->max_output_tokens, &value);
        napi_set_named_property(env, argv[2], "maxOutputTokens", value);
        argc = 3;
    } else if (message->kind == MSG_PENDING_INPUT) {
        napi_create_string_utf8(env, "pending_input", NAPI_AUTO_LENGTH, &argv[0]);
        napi_create_object(env, &argv[2]);
        napi_value value;
        napi_set_named_property(env, argv[2], "sessionId", make_string(env, &message->data));
        napi_create_bigint_uint64(env, message->run_id, &value);
        napi_set_named_property(env, argv[2], "runId", value);
        argc = 3;
    } else if (message->kind == MSG_RUN_THREAD_HOLD) {
        napi_create_string_utf8(env, "run_thread_hold", NAPI_AUTO_LENGTH, &argv[0]);
        napi_create_uint32(env, message->status, &argv[2]);
        argc = 3;
    } else if (message->kind == MSG_UI) {
        napi_create_string_utf8(env, "ui", NAPI_AUTO_LENGTH, &argv[0]);
        argv[2] = make_string(env, &message->data);
        argc = 3;
    } else {
        session->running = 0;
        session_ref_dispatch(env, session, false);
        napi_value result, value;
        napi_create_object(env, &result);
        napi_create_uint32(env, message->status, &value);
        napi_set_named_property(env, result, "status", value);
        napi_create_string_utf8(env, status_name(message->status), NAPI_AUTO_LENGTH, &value);
        napi_set_named_property(env, result, "statusName", value);
        napi_create_uint32(env, message->result.stop_reason_code, &value);
        napi_set_named_property(env, result, "stopReasonCode", value);
        napi_create_uint32(env, message->result.turns, &value);
        napi_set_named_property(env, result, "turns", value);
        napi_create_uint32(env, message->result.tool_calls, &value);
        napi_set_named_property(env, result, "toolCalls", value);
        napi_create_uint32(env, message->result.input_accepted_count, &value);
        napi_set_named_property(env, result, "inputAccepted", value);
        napi_create_uint32(env, message->result.input_adopted_count, &value);
        napi_set_named_property(env, result, "inputAdopted", value);
        napi_create_uint32(env, message->result.transcript_outcome_code, &value);
        napi_set_named_property(env, result, "transcriptOutcomeCode", value);
        napi_create_uint32(env, message->result.transcript_error_code, &value);
        napi_set_named_property(env, result, "transcriptErrorCode", value);
        napi_create_uint32(env, message->result.checkpoint_outcome_code, &value);
        napi_set_named_property(env, result, "checkpointOutcomeCode", value);
        napi_get_boolean(env, (message->result.result_flags & METASK_AGENTCORE_RUN_RESULT_COMPACTION_RECOMMENDED) != 0, &value);
        napi_set_named_property(env, result, "compactionRecommended", value);
        napi_create_bigint_uint64(env, message->result.durable_usage_bytes, &value);
        napi_set_named_property(env, result, "durableUsageBytes", value);
        napi_create_bigint_uint64(env, message->result.required_checkpoint_bytes, &value);
        napi_set_named_property(env, result, "requiredCheckpointBytes", value);
        napi_set_named_property(env, result, "diagnostic", make_string(env, &message->data));
        napi_create_string_utf8(env, "done", NAPI_AUTO_LENGTH, &argv[0]);
        argv[1] = result;
        argc = 2;
    }
    if (napi_call_function(env, undefined, callback, argc, argv, NULL) != napi_ok) {
        if (js_env_terminating(env)) session_terminate_active(session);
        if (call) pending_finish(&call->pending, call->failure, (owned_t){0});
    }
done:
    if (call) session_call_release(call);
    free(message->data.ptr);
    free(message);
}

static void session_finalize(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    session_t *session = (session_t *)data;
    if (!session->destroyed) return; /* an open Session is owned by AgentCore; leak rather than free */
    free(session);
}

static int session_has_run_input_constrained(const metask_agentcore_session_api_v1 *table) {
    return metask_agentcore_table_covers(table->struct_size, offsetof(metask_agentcore_session_api_v1, run_input_constrained)) &&
           table->run_input_constrained != NULL;
}

static int session_has_abort_shell(const metask_agentcore_session_api_v1 *table) {
    return metask_agentcore_table_covers(table->struct_size, offsetof(metask_agentcore_session_api_v1, abort_shell)) &&
           table->abort_shell != NULL;
}

static session_t *get_session(napi_env env, napi_value value) {
    void *data = NULL;
    if (napi_get_value_external(env, value, &data) != napi_ok || data == NULL) {
        napi_throw_type_error(env, NULL, "expected a session handle");
        return NULL;
    }
    session_t *session = (session_t *)data;
    if (session->lifecycle_active) {
        napi_throw_error(env, "BUSY", "a Session lifecycle operation is active");
        return NULL;
    }
    if (session->destroyed) {
        napi_throw_error(env, "INVALID_STATE", "session is closed");
        return NULL;
    }
    return session;
}

static bool get_checkpoint_limits(napi_env env, napi_value cfg, metask_agentcore_checkpoint_limits_v1 *limits) {
    *limits = (metask_agentcore_checkpoint_limits_v1){
        .struct_size = sizeof(*limits),
        .hard_bytes = METASK_AGENTCORE_MAX_CHECKPOINT_BYTES_V1,
        .max_section_bytes = 256u * 1024 * 1024,
        .max_string_bytes = 16u * 1024 * 1024,
        .max_messages = 1000000,
        .max_blocks_per_message = 4096,
        .chunk_bytes = METASK_AGENTCORE_MAX_CHECKPOINT_CHUNK_BYTES_V1,
    };
    napi_value value, chunk;
    napi_valuetype type;
    if (!get_optional_object(env, cfg, "limits", &value)) return false;
    if (!value) return true;
    if (napi_get_named_property(env, value, "chunkBytes", &chunk) != napi_ok ||
        napi_typeof(env, chunk, &type) != napi_ok) return false;
    if (type != napi_undefined) {
        double bytes;
        if (type != napi_number) {
            napi_throw_type_error(env, NULL, "chunkBytes must be a number");
            return false;
        }
        if (napi_get_value_double(env, chunk, &bytes) != napi_ok ||
            napi_get_value_uint32(env, chunk, &limits->chunk_bytes) != napi_ok || bytes != limits->chunk_bytes) {
            napi_throw_range_error(env, NULL, "chunkBytes must fit in a uint32");
            return false;
        }
    }
    return get_property_u64(env, value, "hardBytes", &limits->hard_bytes) &&
           get_property_u64(env, value, "maxSectionBytes", &limits->max_section_bytes) &&
           get_property_u64(env, value, "maxStringBytes", &limits->max_string_bytes) &&
           get_property_u64(env, value, "maxMessages", &limits->max_messages) &&
           get_property_u64(env, value, "maxBlocksPerMessage", &limits->max_blocks_per_message);
}

static bool get_durable_budget(napi_env env, napi_value cfg, metask_agentcore_durable_budget_profile_v1 *budget) {
    napi_value value;
    if (!get_optional_object(env, cfg, "durableBudget", &value)) return false;
    if (!value) return true;
    budget->struct_size = sizeof(*budget);
    return get_property_u64(env, value, "hardBytes", &budget->hard_bytes) &&
           get_property_u64(env, value, "softBytes", &budget->soft_bytes) &&
           get_property_u64(env, value, "inputCapBytes", &budget->input_cap_bytes) &&
           get_property_u64(env, value, "providerRequestCapBytes", &budget->provider_request_cap_bytes) &&
           get_property_u64(env, value, "providerResultCapBytes", &budget->provider_result_cap_bytes) &&
           get_property_u64(env, value, "toolResultCapBytes", &budget->tool_result_cap_bytes) &&
           get_property_u64(env, value, "mcpResultCapBytes", &budget->mcp_result_cap_bytes) &&
           get_property_u64(env, value, "auditReserveBytes", &budget->audit_reserve_bytes) &&
           get_property_u64(env, value, "terminalReserveBytes", &budget->terminal_reserve_bytes);
}

typedef struct {
    const uint8_t *ptr;
    size_t len;
    size_t offset;
} checkpoint_input_t;

static uint32_t checkpoint_read(void *ctx, uint8_t *destination, uint64_t capacity, uint64_t *read_len) {
    checkpoint_input_t *input = (checkpoint_input_t *)ctx;
    size_t take = input->len - input->offset;
    if (take > capacity) take = (size_t)capacity;
    if (take != 0) memcpy(destination, input->ptr + input->offset, take);
    input->offset += take;
    *read_len = take;
    return METASK_AGENTCORE_CHECKPOINT_IO_OK;
}

static int get_property_checkpoint(napi_env env, napi_value object, const char *name, checkpoint_input_t *out) {
    napi_value value;
    napi_valuetype type;
    napi_typedarray_type element;
    void *data = NULL;
    size_t len = 0;
    if (napi_get_named_property(env, object, name, &value) != napi_ok) return 0;
    if (napi_typeof(env, value, &type) != napi_ok) return 0;
    if (type == napi_undefined || type == napi_null) return 1;
    if (napi_get_typedarray_info(env, value, &element, &len, &data, NULL, NULL) != napi_ok ||
        element != napi_uint8_array || data == NULL || len == 0) {
        napi_throw_type_error(env, NULL, "checkpoint must be a non-empty Uint8Array");
        return 0;
    }
    out->ptr = (const uint8_t *)data;
    out->len = len;
    return 1;
}

typedef struct {
    string_list_t allow, ask, deny;
    metask_agentcore_permission_rule_set_v1 value;
} permission_rules_t;

static void free_permission_rules(permission_rules_t *rules) {
    free_list(&rules->allow);
    free_list(&rules->ask);
    free_list(&rules->deny);
}

static bool get_permission_rules(napi_env env, napi_value cfg, permission_rules_t *rules) {
    if (!get_string_list(env, cfg, "allow", &rules->allow) ||
        !get_string_list(env, cfg, "ask", &rules->ask) ||
        !get_string_list(env, cfg, "deny", &rules->deny)) return false;
    rules->value = (metask_agentcore_permission_rule_set_v1){
        .struct_size = sizeof(rules->value),
        .allow = rules->allow.views, .allow_count = rules->allow.count,
        .ask = rules->ask.views, .ask_count = rules->ask.count,
        .deny = rules->deny.views, .deny_count = rules->deny.count,
    };
    return true;
}

static napi_value session_update_permission_rules(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    permission_rules_t rules = {0};
    if (get_permission_rules(env, argv[1], &rules)) {
        session_t *session = get_session(env, argv[0]);
        if (session) {
            metask_agentcore_owned_bytes_v1 diagnostic = {0};
            uint32_t status = g_api->session_control->update_permission_rules(session->handle, &rules.value, &diagnostic);
            if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "session_control.update_permission_rules", status, &diagnostic);
            else g_api->buffer_release(&diagnostic);
        }
    }
    free_permission_rules(&rules);
    return NULL;
}

typedef struct {
    metask_agentcore_skill_policy_v1 value;
    string_list_t ids;
} skill_policy_t;

static bool get_skill_policy(napi_env env, napi_value value, skill_policy_t *policy) {
    napi_value states;
    napi_valuetype type;
    if (!get_string_list(env, value, "grantedSkillIds", &policy->ids) ||
        napi_get_named_property(env, value, "grantedSkillStates", &states) != napi_ok ||
        napi_typeof(env, states, &type) != napi_ok) return false;
    policy->value.struct_size = sizeof(policy->value);
    policy->value.granted_skill_ids = policy->ids.views;
    policy->value.granted_skill_id_count = policy->ids.count;
    if (type == napi_undefined) return true;
    napi_typedarray_type element;
    size_t count;
    void *data;
    if (napi_get_typedarray_info(env, states, &element, &count, &data, NULL, NULL) != napi_ok ||
        element != napi_uint32_array || count != policy->ids.count) {
        napi_throw_type_error(env, NULL, "grantedSkillStates needs one state per granted Skill id");
        return false;
    }
    policy->value.granted_skill_states = count ? data : NULL;
    return true;
}

static napi_value skill_bind_policy(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    skill_policy_t policy = {0};
    metask_agentcore_skill_catalog *catalog = NULL;
    if (get_skill_policy(env, argv[2], &policy) && get_optional_catalog(env, argv[1], &catalog)) {
        session_t *session = get_session(env, argv[0]);
        if (session) {
            metask_agentcore_owned_bytes_v1 diagnostic = {0};
            uint32_t status = g_api->skill->bind_policy(session->handle, catalog, &policy.value, &diagnostic);
            if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "skill.bind_policy", status, &diagnostic);
            else g_api->buffer_release(&diagnostic);
        }
    }
    free_list(&policy.ids);
    return NULL;
}

/* sessionCreate(runtime, config, dispatch, output: { restoreReport }) */
static napi_value session_create(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    runtime_t *runtime = get_runtime(env, argv[0]);
    if (runtime == NULL) return NULL;
    napi_value cfg = argv[1];

    owned_t api_key = {0}, base_url = {0}, workspace_root = {0}, workspace_home = {0}, model = {0};
    owned_t new_session_id = {0}, saved_session_id = {0}, initial_goal = {0};
    uint32_t persist_transcript = 0;
    uint32_t auto_title_code = METASK_AGENTCORE_AUTO_TITLE_DEFAULT;
    uint32_t sync_gate_code = METASK_AGENTCORE_SYNC_GATE_OFF;
    uint32_t callback_flags = 0;
    uint32_t pending_input_enabled = 0;
    string_list_t tools = {0};
    permission_rules_t rules = {0};
    skill_policy_t policy = {0};
    metask_agentcore_durable_budget_profile_v1 budget = {0};
    metask_agentcore_checkpoint_limits_v1 limits;
    model_capabilities_t model_capabilities = {0};
    prompt_profile_t prompt_profile = {0};
    metask_agentcore_session_host_config_v1 host;
    memset(&host, 0, sizeof(host));
    host.struct_size = (uint32_t)sizeof(host);
    session_t *session = NULL;
    napi_value external = NULL;
    checkpoint_input_t checkpoint = {0};
    metask_agentcore_team_config_v1 team = {0};
    metask_agentcore_mcp_selection_v1 selection = {0};
    napi_value membership;
    if (!get_optional_object(env, cfg, "team", &membership)) goto done;
    if (membership) {
        team.struct_size = sizeof(team);
        if (!get_property_u32(env, membership, "roleCode", &team.role_code) ||
            !get_owned_view(env, membership, "teamName", &team.team_name) ||
            !get_owned_view(env, membership, "memberName", &team.member_name) ||
            !get_owned_view(env, membership, "leadSessionId", &team.lead_session_id) ||
            !get_owned_view(env, membership, "memberLease", &team.member_lease)) goto done;
        host.team = &team;
    }
    napi_value selectors;
    if (napi_get_named_property(env, cfg, "mcpSelection", &selectors) != napi_ok ||
        !get_mcp_selection(env, selectors, &selection)) goto done;
    if (selection.struct_size) host.mcp_selection = &selection;

    if (!get_property_u32(env, cfg, "provider", &host.provider_kind_code) ||
        !get_property_u32(env, cfg, "protocol", &host.protocol_kind_code) ||
        !get_property_u32(env, cfg, "permissionMode", &host.permission_mode_code) ||
        !get_property_u32(env, cfg, "shell", &host.shell_policy_code) ||
        !get_property_string(env, cfg, "apiKey", &api_key) ||
        !get_property_string(env, cfg, "baseUrl", &base_url) ||
        !get_property_string(env, cfg, "workspaceRoot", &workspace_root) ||
        !get_property_string(env, cfg, "workspaceHome", &workspace_home) ||
        !get_property_string(env, cfg, "newSessionId", &new_session_id) ||
        !get_property_string(env, cfg, "savedSessionId", &saved_session_id) ||
        !get_property_string(env, cfg, "initialGoalJson", &initial_goal) ||
        !get_property_u32(env, cfg, "persistTranscript", &persist_transcript) ||
        !get_property_u32(env, cfg, "autoTitleCode", &auto_title_code) ||
        !get_property_u32(env, cfg, "syncGateCode", &sync_gate_code) ||
        !get_property_u32(env, cfg, "callbackFlags", &callback_flags) ||
        !get_property_u32(env, cfg, "pendingInputEnabled", &pending_input_enabled) ||
        !get_property_string(env, cfg, "model", &model) ||
        !get_string_list(env, cfg, "tools", &tools) ||
        !get_permission_rules(env, cfg, &rules) ||
        !get_property_u32(env, cfg, "runJournalMode", &host.run_journal_mode_code) ||
        !get_durable_budget(env, cfg, &budget) ||
        !get_model_capabilities(env, cfg, "modelCapabilities", &model_capabilities) ||
        !get_property_prompt_profile(env, cfg, "promptProfile", &prompt_profile))
        goto done;
    if (!get_property_checkpoint(env, cfg, "checkpoint", &checkpoint)) goto done;
    if (checkpoint.ptr && !get_checkpoint_limits(env, cfg, &limits)) goto done;
    napi_value skill_policy, skill_catalog;
    if (!get_optional_object(env, cfg, "skillPolicy", &skill_policy) ||
        (skill_policy && !get_skill_policy(env, skill_policy, &policy)) ||
        napi_get_named_property(env, cfg, "skillCatalog", &skill_catalog) != napi_ok ||
        !get_optional_catalog(env, skill_catalog, &host.skill_catalog)) goto done;
    if (skill_policy) host.skill_policy = &policy.value;

    host.api_key = view_of(&api_key);
    host.base_url = view_of(&base_url);
    host.workspace_root = view_of(&workspace_root);
    host.workspace_home = view_of(&workspace_home);
    host.allowed_tools = tools.views;
    host.allowed_tool_count = tools.count;
    host.model_capabilities = model_capabilities.entries;
    host.model_capability_count = model_capabilities.count;
    if (budget.struct_size) host.durable_budget = &budget;
    if (rules.allow.count || rules.ask.count || rules.deny.count) host.permission_rules = &rules.value;
    metask_agentcore_session_create_config_v1 config;
    memset(&config, 0, sizeof(config));
    config.struct_size = (uint32_t)sizeof(config);
    config.host = &host;
    config.model = view_of(&model);
    if (prompt_profile.value.struct_size != 0) config.prompt_profile = &prompt_profile.value;
    config.new_session_id = view_of(&new_session_id);
    config.saved_session_id = view_of(&saved_session_id);
    config.persist_transcript = persist_transcript;
    config.auto_title_code = auto_title_code;
    config.sync_gate_code = sync_gate_code;

    session = (session_t *)calloc(1, sizeof(session_t));
    if (session == NULL) {
        napi_throw_error(env, NULL, "out of memory");
        goto done;
    }
    session->runtime = runtime;
    atomic_init(&session->constraint_owners, 0);
    atomic_init(&session->abort_reason, METASK_AGENTCORE_ABORT_USER_REQUEST);
    atomic_init(&session->abort_run_id, 0);
    atomic_init(&session->abort_sent_run_id, 0);
    atomic_init(&session->abort_compact_id, 0);
    atomic_init(&session->abort_compact_sent_id, 0);
    atomic_init(&session->compact_in_kernel_id, 0);
    atomic_init(&session->env_terminating, false);
    napi_value resource_name;
    napi_create_string_utf8(env, "metacodes.session", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_threadsafe_function(env, argv[2], NULL, resource_name, 0, 1, NULL, NULL,
                                        session, session_call_js, &session->tsfn) != napi_ok) {
        napi_throw_error(env, NULL, "cannot create the event dispatcher");
        free(session);
        session = NULL;
        goto done;
    }
    ref_locked(env, &session->tsfn, false);
    if (runtime->worker && napi_add_env_cleanup_hook(env, session_cleanup, session) != napi_ok) {
        release_locked(&session->tsfn, napi_tsfn_abort);
        free(session);
        session = NULL;
        napi_throw_error(env, NULL, "cannot register Session cleanup");
        goto done;
    }

    session->cleanup_registered = runtime->worker;
    metask_agentcore_session_callbacks_v1 callbacks;
    memset(&callbacks, 0, sizeof(callbacks));
    callbacks.struct_size = (uint32_t)sizeof(callbacks);
    callbacks.ctx = session;
    callbacks.on_event = session_on_event;
    callbacks.on_ui_request = session_on_ui_request;
    callbacks.release_response = session_release_response;
    callbacks.flags = callback_flags;
    callbacks.on_pending_input = pending_input_enabled ? session_pending_input : NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0}, report = {NULL, 0};
    uint32_t status;
    if (checkpoint.ptr != NULL) {
        metask_agentcore_checkpoint_source_v1 source;
        memset(&source, 0, sizeof(source));
        source.struct_size = (uint32_t)sizeof(source);
        source.ctx = &checkpoint;
        source.read = checkpoint_read;
        metask_agentcore_session_restore_config_v1 restore;
        memset(&restore, 0, sizeof(restore));
        restore.struct_size = (uint32_t)sizeof(restore);
        restore.host = &host;
        restore.source = &source;
        restore.limits = &limits;
        status = g_api->session_control->restore(runtime->handle, &restore, &callbacks, &session->handle, &report, &diagnostic);
    } else if (initial_goal.len != 0) {
        const metask_agentcore_session_control_api_v1 *control = g_api->session_control;
        if (!metask_agentcore_table_covers(control->struct_size, offsetof(metask_agentcore_session_control_api_v1, initialize)) ||
        control->initialize == NULL) {
            session_release_dispatch(env, session, napi_tsfn_abort);
            free(session);
            session = NULL;
            napi_throw_error(env, NULL, "Session initialization is unavailable in this library");
            goto done;
        }
        metask_agentcore_session_initialize_config_v1 initialize;
        memset(&initialize, 0, sizeof(initialize));
        initialize.struct_size = sizeof(initialize);
        initialize.create_config = &config;
        initialize.initial_goal_json = view_of(&initial_goal);
        status = control->initialize(runtime->handle, &initialize, &callbacks, &session->handle, NULL, &diagnostic);
    } else {
        status = g_api->session->create(runtime->handle, &config, &callbacks, &session->handle, &diagnostic);
    }
    if (status != METASK_AGENTCORE_STATUS_OK) {
        session_release_dispatch(env, session, napi_tsfn_abort);
        free(session);
        session = NULL;
        throw_status(env, checkpoint.ptr != NULL ? "session.restore" : "session.create", status, &diagnostic);
        goto done;
    }
    g_api->buffer_release(&diagnostic);
    session_register(runtime, session);
    napi_create_external(env, session, session_finalize, NULL, &external);
    if (report.len != 0) {
        napi_value text;
        napi_create_string_utf8(env, (const char *)report.ptr, (size_t)report.len, &text);
        napi_set_named_property(env, argv[3], "restoreReport", text);
    }
    g_api->buffer_release(&report);

done:
    free((void *)team.team_name.ptr);
    free((void *)team.member_name.ptr);
    free((void *)team.lead_session_id.ptr);
    free((void *)team.member_lease.ptr);
    free_mcp_selection(&selection);
    free(api_key.ptr);
    free(base_url.ptr);
    free(workspace_root.ptr);
    free(workspace_home.ptr);
    free(model.ptr);
    free(new_session_id.ptr);
    free(saved_session_id.ptr);
    free(initial_goal.ptr);
    free_list(&tools);
    free_permission_rules(&rules);
    free_list(&policy.ids);
    free_model_capabilities(&model_capabilities);
    free_prompt_profile(&prompt_profile);
    return external;
}

static THREAD_RESULT run_thread(void *arg) {
    session_t *session = (session_t *)arg;
    runtime_t *runtime = session->runtime;
    metask_agentcore_run_input_v1 input;
    memset(&input, 0, sizeof(input));
    input.struct_size = (uint32_t)sizeof(input);
    input.kind_code = session->input_kind;
    if (input.kind_code == METASK_AGENTCORE_RUN_INPUT_TEXT) input.text = view_of(&session->payload.text);
    if (input.kind_code == METASK_AGENTCORE_RUN_INPUT_SKILL) {
        input.skill_id = view_of(&session->payload.skill_id);
        input.catalog_revision = view_of(&session->payload.catalog_revision);
        input.arguments_json = view_of(&session->payload.arguments_json);
    }
    input.parts = session->payload.parts.parts;
    input.part_count = session->payload.parts.count;
    metask_agentcore_run_options_v1 options;
    memset(&options, 0, sizeof(options));
    options.struct_size = (uint32_t)sizeof(options);
    options.max_turns = session->max_turns;
    options.stream_retry_budget = session->stream_retry_budget;
    options.time_context_code = session->time_context_code;
    options.utc_offset_minutes = session->utc_offset_minutes;
    options.context_blocks = session->payload.context.blocks;
    options.context_block_count = session->payload.context.count;
    message_t *message = (message_t *)calloc(1, sizeof(message_t));
    metask_agentcore_run_result_v1 local_result;
    metask_agentcore_run_result_v1 *result = message ? &message->result : &local_result;
    memset(result, 0, sizeof(*result));
    result->struct_size = (uint32_t)sizeof(*result);
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status;
    if (session->hold_run_thread) run_thread_hold(session, 1);
    int aborted = session->run_id &&
        (atomic_load(&session->abort_run_id) == session->run_id || atomic_load(&session->env_terminating));
    if (!aborted && session->hold_run_thread) {
        run_thread_hold(session, 2);
        if (atomic_load(&session->env_terminating)) aborted = 1;
    }
    if (!aborted) {
        mutex_lock(&runtime->host_mutex);
        if (!session->tsfn) aborted = 1;
        mutex_unlock(&runtime->host_mutex);
    }
    if (aborted) {
        status = METASK_AGENTCORE_STATUS_OK;
        result->stop_reason_code = METASK_AGENTCORE_STOP_ABORTED;
    } else if (session->constraints) {
        status = g_api->session->run_input_constrained(session->handle, session->run_id, &input, &options, session->constraints, result, &diagnostic);
    } else status = g_api->session->run_input(session->handle, session->run_id, &input, &options, result, &diagnostic);
    if (session->constraints) {
        if (session->constraints->ctx) constraint_drop((constraint_context_t *)session->constraints->ctx);
        free((void *)session->constraints->policy_json.ptr);
        free(session->constraints);
        session->constraints = NULL;
    }
    free_run_payload(&session->payload);
    if (message == NULL) {
        g_api->buffer_release(&diagnostic);
        thread_finished(runtime);
        return THREAD_DONE; /* out of memory: the Promise cannot be settled */
    }
    message->kind = MSG_DONE;
    message->status = status;
    message->data = copy_bytes(diagnostic.ptr, (size_t)diagnostic.len);
    g_api->buffer_release(&diagnostic);
    session_send(session, message);
    thread_finished(runtime);
    return THREAD_DONE;
}

/* sessionRun(session, runId, text, maxTurns, streamRetryBudget): starts the Run;
 * completion is a "done" dispatch. */
static napi_value session_run(napi_env env, napi_callback_info info) {
    size_t argc = 13;
    napi_value argv[13];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    if (session->running) {
        napi_throw_error(env, "BUSY", "a Run is already active on this session");
        return NULL;
    }
    uint64_t run_id = 0;
    uint32_t max_turns = 0;
    uint32_t stream_retry_budget = 0;
    uint32_t input_kind = METASK_AGENTCORE_RUN_INPUT_TEXT;
    run_payload_t payload = {0};
    if (argc < 13 || !get_u64(env, argv[1], "runId", &run_id) ||
        napi_get_value_uint32(env, argv[11], &session->time_context_code) != napi_ok ||
        napi_get_value_int32(env, argv[12], &session->utc_offset_minutes) != napi_ok ||
        napi_get_value_uint32(env, argv[3], &max_turns) != napi_ok ||
        napi_get_value_uint32(env, argv[4], &stream_retry_budget) != napi_ok ||
        napi_get_value_uint32(env, argv[5], &input_kind) != napi_ok) {
        bool pending = false;
        napi_is_exception_pending(env, &pending);
        if (!pending) napi_throw_type_error(env, NULL, "invalid Run arguments");
        return NULL;
    }
    if (input_kind == METASK_AGENTCORE_RUN_INPUT_SKILL) {
        if (!get_property_string(env, argv[2], "skillId", &payload.skill_id) ||
            !get_property_string(env, argv[2], "catalogRevision", &payload.catalog_revision) ||
            !get_property_string(env, argv[2], "argumentsJson", &payload.arguments_json)) {
            free_run_payload(&payload);
            return NULL;
        }
    } else if (input_kind == METASK_AGENTCORE_RUN_INPUT_MULTIMODAL) {
        if (!get_input_parts(env, argv[2], &payload.parts)) return NULL;
    } else if (!get_string(env, argv[2], &payload.text)) return NULL;
    session->run_id = run_id;
    atomic_store(&session->abort_reason, METASK_AGENTCORE_ABORT_USER_REQUEST);
    atomic_store(&session->abort_run_id, 0);
    atomic_store(&session->abort_sent_run_id, 0);
    session->held_admitted_run_id = 0;
    if (argc >= 11 && !get_context_blocks(env, argv[10], &payload.context)) {
        free_run_payload(&payload);
        return NULL;
    }
    if (argc >= 7) {
        napi_valuetype type;
        napi_typeof(env, argv[6], &type);
        if (type == napi_string) {
            if (!session_has_run_input_constrained(g_api->session)) {
                free_run_payload(&payload); napi_throw_error(env, "UNSUPPORTED", "the library has no per-Run constraints extension"); return NULL;
            }
            owned_t json;
            if (!get_string(env, argv[6], &json)) { free_run_payload(&payload); return NULL; }
            metask_agentcore_run_constraints_v1 *descriptor = calloc(1, sizeof(*descriptor));
            if (!descriptor) { free_run_payload(&payload); free(json.ptr); napi_throw_error(env, NULL, "out of memory"); return NULL; }
            descriptor->struct_size = sizeof(*descriptor);
            descriptor->policy_json = view_of(&json);
            uint32_t enabled = 0;
            if (argc >= 9) napi_get_value_uint32(env, argv[8], &enabled);
            if (enabled) {
                constraint_context_t *ctx = calloc(1, sizeof(*ctx));
                if (!ctx) { free_run_payload(&payload); free(json.ptr); free(descriptor); napi_throw_error(env,NULL,"out of memory"); return NULL; }
                int64_t token = 0;
                napi_get_value_int64(env, argv[7], &token);
                ctx->release_message = calloc(1, sizeof(message_t));
                if (!ctx->release_message) { free(ctx); free(descriptor); free(json.ptr); free_run_payload(&payload); napi_throw_error(env, NULL, "out of memory"); return NULL; }
                ctx->session = session; ctx->id = (uint64_t)token; atomic_init(&ctx->refs, 1);
                descriptor->ctx = ctx; descriptor->on_request = constraint_request;
                descriptor->retain = constraint_retain; descriptor->release = constraint_release;
            }
            session->constraints = descriptor;
        }
    }
    uint32_t hold = 0;
    if (argc >= 10) napi_get_value_uint32(env, argv[9], &hold);
    session->hold_run_thread = hold != 0;
    session->input_kind = input_kind;
    session->payload = payload;
    session->max_turns = max_turns;
    session->stream_retry_budget = stream_retry_budget;
    session->running = 1;
    session_ref_dispatch(env, session, true);
    thread_started(session->runtime);
    int failed = spawn_detached_thread(run_thread, session, 8 * 1024 * 1024);
    if (failed) {
        thread_finished(session->runtime);
        session->running = 0;
        session_ref_dispatch(env, session, false);
        free_run_payload(&session->payload);
        if (session->constraints) {
            if (session->constraints->ctx) constraint_drop((constraint_context_t *)session->constraints->ctx);
            free((void *)session->constraints->policy_json.ptr); free(session->constraints); session->constraints = NULL;
        }
        napi_throw_error(env, NULL, "cannot start the Run thread");
    }
    return NULL;
}

static napi_value session_abort(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    uint64_t run_id = 0;
    uint32_t reason = 0;
    if (argc >= 3 && !get_u64(env, argv[1], "runId", &run_id)) return NULL;
    if (argc < 3 || !run_id ||
        napi_get_value_uint32(env, argv[2], &reason) != napi_ok) {
        napi_throw_type_error(env, NULL, "expected (session, runId, reason)");
        return NULL;
    }
    bool latest = run_id == session->run_id;
    if (latest) {
        if (atomic_load(&session->abort_run_id) != run_id) {
            atomic_store(&session->abort_reason, reason);
            atomic_store(&session->abort_run_id, run_id);
        }
        reason = atomic_load(&session->abort_reason);
    }
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session->abort(session->handle, run_id, reason, &diagnostic);
    g_api->buffer_release(&diagnostic);
    if (latest && (status == METASK_AGENTCORE_STATUS_OK || status == METASK_AGENTCORE_STATUS_TOO_LATE))
        atomic_store(&session->abort_sent_run_id, run_id);
    napi_value value;
    napi_create_string_utf8(env, status_name(status), NAPI_AUTO_LENGTH, &value);
    return value;
}

static napi_value session_abort_shell(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    int64_t operation_id = 0;
    if (argc < 2 || napi_get_value_int64(env, argv[1], &operation_id) != napi_ok || operation_id < 0) {
        napi_throw_type_error(env, NULL, "operationId must be a non-negative integer");
        return NULL;
    }
    if (!session_has_abort_shell(g_api->session)) {
        napi_throw_error(env, "UNSUPPORTED", "the library has no shell abort extension");
        return NULL;
    }
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session->abort_shell(session->handle, (uint64_t)operation_id, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.abort_shell", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_table_tails(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (g_api == NULL) {
        napi_throw_error(env, "NOT_LOADED", "the AgentCore library is not loaded");
        return NULL;
    }
    uint32_t struct_size = 0;
    bool abort_shell = false;
    if (argc < 2 || napi_get_value_uint32(env, argv[0], &struct_size) != napi_ok ||
        napi_get_value_bool(env, argv[1], &abort_shell) != napi_ok) {
        napi_throw_type_error(env, NULL, "expected (structSize, abortShell)");
        return NULL;
    }
    metask_agentcore_session_api_v1 table = *g_api->session;
    table.struct_size = struct_size;
    if (!abort_shell) table.abort_shell = NULL;
    napi_value result, constrained, shell;
    napi_create_object(env, &result);
    napi_get_boolean(env, session_has_run_input_constrained(&table), &constrained);
    napi_get_boolean(env, session_has_abort_shell(&table), &shell);
    napi_set_named_property(env, result, "runInputConstrained", constrained);
    napi_set_named_property(env, result, "abortShell", shell);
    return result;
}

static bool has_import_progress(uint32_t size) {
    return metask_agentcore_table_covers(size, offsetof(metask_agentcore_transcript_api_v1, import_progress)) &&
           g_api->transcript->import_progress != NULL;
}

static napi_value runtime_transcript_import_progress(napi_env env, napi_callback_info info) {
    if (!has_import_progress(g_api->transcript->struct_size)) {
        napi_throw_error(env, "UNSUPPORTED", "the library has no import_progress extension");
        return NULL;
    }
    return runtime_json(env, info, "transcript.import_progress", g_api->transcript->import_progress);
}

static napi_value transcript_table_has_import_progress(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (g_api == NULL) {
        napi_throw_error(env, "NOT_LOADED", "the AgentCore library is not loaded");
        return NULL;
    }
    uint32_t struct_size = 0;
    if (argc < 1 || napi_get_value_uint32(env, argv[0], &struct_size) != napi_ok) {
        napi_throw_type_error(env, NULL, "expected (structSize)");
        return NULL;
    }
    if (struct_size > g_api->transcript->struct_size) struct_size = g_api->transcript->struct_size;
    napi_value result;
    napi_get_boolean(env, has_import_progress(struct_size), &result);
    return result;
}

typedef struct {
    metask_agentcore_skill_catalog_query_v1 value;
    owned_t root, home, epoch;
    metask_agentcore_skill_source_v1 *sources;
    owned_t *strings;
    metask_agentcore_skill_catalog *handle;
} catalog_query_t;

static void free_catalog_query(catalog_query_t *query) {
    if (query->handle) {
        metask_agentcore_owned_bytes_v1 diagnostic = {0};
        g_api->skill->release_catalog(query->handle, &diagnostic);
        g_api->buffer_release(&diagnostic);
    }
    free(query->root.ptr);
    free(query->home.ptr);
    free(query->epoch.ptr);
    for (size_t i = 0; i < query->value.additional_source_count * 3; ++i) free(query->strings[i].ptr);
    free(query->strings);
    free(query->sources);
}

static bool get_property_i32(napi_env env, napi_value object, const char *name, int32_t *out) {
    napi_value value;
    return napi_get_named_property(env, object, name, &value) == napi_ok &&
           napi_get_value_int32(env, value, out) == napi_ok;
}

static bool get_catalog_query(napi_env env, napi_value request, catalog_query_t *query) {
    metask_agentcore_skill_catalog_query_v1 *value = &query->value;
    napi_value sources;
    uint32_t count;
    if (!get_property_string(env, request, "workspaceRoot", &query->root) ||
        !get_property_string(env, request, "workspaceHome", &query->home) ||
        !get_property_string(env, request, "workspaceEpoch", &query->epoch) ||
        !get_property_i32(env, request, "defaultUserSourcePriority", &value->default_user_source_priority) ||
        !get_property_i32(env, request, "defaultWorkspaceSourcePriority", &value->default_workspace_source_priority) ||
        napi_get_named_property(env, request, "additionalSources", &sources) != napi_ok ||
        napi_get_array_length(env, sources, &count) != napi_ok) return false;
    value->struct_size = sizeof(*value);
    value->workspace_root = view_of(&query->root);
    value->workspace_home = view_of(&query->home);
    value->workspace_epoch = view_of(&query->epoch);
    if (!count) return true;
    query->sources = calloc(count, sizeof(*query->sources));
    query->strings = calloc(count, 3 * sizeof(*query->strings));
    if (!query->sources || !query->strings) {
        napi_throw_error(env, NULL, "out of memory");
        return false;
    }
    value->additional_sources = query->sources;
    value->additional_source_count = count;
    for (uint32_t i = 0; i < count; i++) {
        napi_value entry;
        metask_agentcore_skill_source_v1 *source = &query->sources[i];
        owned_t *strings = &query->strings[(size_t)i * 3];
        if (napi_get_element(env, sources, i, &entry) != napi_ok ||
            !get_property_u32(env, entry, "scopeCode", &source->scope_code) ||
            !get_property_i32(env, entry, "priority", &source->priority) ||
            !get_property_string(env, entry, "root", &strings[0]) ||
            !get_property_string(env, entry, "sourceInstanceId", &strings[1]) ||
            !get_property_string(env, entry, "skillNamespace", &strings[2])) return false;
        source->struct_size = sizeof(*source);
        source->root = view_of(&strings[0]);
        source->source_instance_id = view_of(&strings[1]);
        source->skill_namespace = view_of(&strings[2]);
    }
    return true;
}

static napi_value catalog_result(napi_env env, runtime_t *runtime, catalog_query_t *query, napi_value descriptor) {
    napi_value result, object;
    catalog_t *catalog = calloc(1, sizeof(*catalog));
    if (!catalog || napi_create_object(env, &result) != napi_ok ||
        napi_create_object(env, &object) != napi_ok ||
        napi_type_tag_object(env, object, &catalog_tag) != napi_ok ||
        napi_set_named_property(env, result, "catalog", object) != napi_ok ||
        napi_set_named_property(env, result, "descriptor", descriptor) != napi_ok ||
        napi_wrap(env, object, catalog, catalog_finalize, NULL, NULL) != napi_ok) {
        free(catalog);
        napi_throw_error(env, NULL, "cannot create Skill catalog");
        return NULL;
    }
    catalog->handle = query->handle;
    query->handle = NULL;
    catalog->runtime = runtime;
    catalog->next = runtime->catalogs;
    runtime->catalogs = catalog;
    return result;
}

static napi_value session_update_mcp_selection(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    metask_agentcore_mcp_selection_v1 selection = {0};
    if (get_mcp_selection(env, argv[1], &selection)) {
        metask_agentcore_owned_bytes_v1 diagnostic = {0};
        uint32_t status = g_api->mcp->update_selection(session->handle, &selection, &diagnostic);
        if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "mcp.update_selection", status, &diagnostic);
        else g_api->buffer_release(&diagnostic);
    }
    free_mcp_selection(&selection);
    return NULL;
}

typedef enum { WORK_COMPACT, WORK_TRANSFER, WORK_CATALOG, WORK_MCP_REFRESH, WORK_MCP_APPLY } work_kind_t;

typedef struct {
    work_kind_t kind;
    napi_threadsafe_function completion;
    napi_ref owner;
    napi_deferred deferred;
    const char *operation;
    uint32_t status;
    metask_agentcore_owned_bytes_v1 diagnostic;
    session_t *session;
    uint64_t operation_id;
    metask_agentcore_compact_result_v1 compact;
    runtime_t *runtime;
    metask_agentcore_json_request_fn_v1 transfer;
    union {
        catalog_query_t query;
        owned_t request;
        uint64_t generation;
        struct {
            metask_agentcore_mcp_configuration_v1 configuration;
            metask_agentcore_mcp_apply_report_v1 report;
        } mcp;
    };
    metask_agentcore_owned_bytes_v1 output;
} session_work_t;

static void free_session_work(session_work_t *work) {
    if (work->kind == WORK_CATALOG) free_catalog_query(&work->query);
    if (work->kind == WORK_TRANSFER) free(work->request.ptr);
    if (work->kind == WORK_MCP_APPLY) free_mcp_servers(&work->mcp.configuration);
    free(work);
}

static void set_bigint(napi_env env, napi_value result, const char *name, uint64_t n) {
    napi_value value;
    napi_create_bigint_uint64(env, n, &value);
    napi_set_named_property(env, result, name, value);
}

static napi_value compact_result(napi_env env, session_work_t *work) {
    const metask_agentcore_compact_result_v1 *compact = &work->compact;
    napi_value result, value;
    napi_create_object(env, &result);
    napi_create_uint32(env, compact->outcome_code, &value);
    napi_set_named_property(env, result, "outcomeCode", value);
    set_bigint(env, result, "beforeContextTokens", compact->before_context_tokens);
    set_bigint(env, result, "afterContextTokens", compact->after_context_tokens);
    set_bigint(env, result, "inputTokens", compact->input_tokens);
    set_bigint(env, result, "outputTokens", compact->output_tokens);
    set_bigint(env, result, "cacheReadInputTokens", compact->cache_read_input_tokens);
    set_bigint(env, result, "cacheCreationInputTokens", compact->cache_creation_input_tokens);
    set_bigint(env, result, "windowTokens", compact->window_tokens);
    set_bigint(env, result, "manualCompactThreshold", compact->manual_compact_threshold);
    napi_create_uint32(env, compact->transcript_outcome_code, &value);
    napi_set_named_property(env, result, "transcriptOutcomeCode", value);
    napi_create_uint32(env, compact->transcript_error_code, &value);
    napi_set_named_property(env, result, "transcriptErrorCode", value);
    napi_create_string_utf8(env, work->diagnostic.ptr ? (const char *)work->diagnostic.ptr : "",
                            (size_t)work->diagnostic.len, &value);
    napi_set_named_property(env, result, "diagnostic", value);
    return result;
}

static napi_value mcp_work_result(napi_env env, session_work_t *work) {
    if (work->status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, work->operation, work->status, &work->diagnostic);
        return NULL;
    }
    g_api->buffer_release(&work->diagnostic);
    napi_value result, disposition;
    if (work->kind == WORK_MCP_REFRESH) {
        napi_create_bigint_uint64(env, work->generation, &result);
        return result;
    }
    const metask_agentcore_mcp_apply_report_v1 *report = &work->mcp.report;
    napi_create_object(env, &result);
    napi_create_uint32(env, report->disposition_code, &disposition);
    napi_set_named_property(env, result, "dispositionCode", disposition);
    set_bigint(env, result, "desiredRevision", report->desired_revision);
    set_bigint(env, result, "activeRevision", report->active_revision);
    set_bigint(env, result, "catalogGeneration", report->catalog_generation);
    return result;
}

static void session_work_complete(napi_env env, napi_value callback, void *context, void *data) {
    session_work_t *work = data;
    if (!env) {
        g_api->buffer_release(&work->output);
        g_api->buffer_release(&work->diagnostic);
    } else {
        napi_value result = NULL;
        if (work->kind == WORK_COMPACT) {
            work->session->running = 0;
            work->session->compact_id = 0;
            if (work->status == METASK_AGENTCORE_STATUS_OK) {
                result = compact_result(env, work);
                g_api->buffer_release(&work->diagnostic);
            } else throw_status(env, work->operation, work->status, &work->diagnostic);
        } else {
            if (work->kind == WORK_MCP_REFRESH || work->kind == WORK_MCP_APPLY)
                result = mcp_work_result(env, work);
            else result = json_output(env, work->operation, work->status, &work->output, &work->diagnostic);
            if (result && work->kind == WORK_CATALOG) result = catalog_result(env, work->runtime, &work->query, result);
            work->runtime->transfers--;
        }
        if (result) napi_resolve_deferred(env, work->deferred, result);
        else {
            napi_value error;
            napi_get_and_clear_last_exception(env, &error);
            napi_reject_deferred(env, work->deferred, error);
        }
        napi_delete_reference(env, work->owner);
    }
    free_session_work(work);
}

static THREAD_RESULT session_work_thread(void *arg) {
    session_work_t *work = arg;
    runtime_t *runtime = work->runtime;
    napi_threadsafe_function completion = work->completion;
    if (work->kind == WORK_COMPACT) {
        session_t *session = work->session;
        uint64_t cid = work->operation_id;
        atomic_store(&session->compact_in_kernel_id, cid);
        bool skip = atomic_load(&session->env_terminating) ||
                    (cid != 0 && atomic_load(&session->abort_compact_id) == cid);
        if (!skip) {
            mutex_lock(&runtime->host_mutex);
            if (!session->tsfn) skip = true;
            mutex_unlock(&runtime->host_mutex);
        }
        if (skip) {
            atomic_store(&session->compact_in_kernel_id, 0);
            work->status = METASK_AGENTCORE_STATUS_OK;
            work->compact.outcome_code = METASK_AGENTCORE_COMPACT_ABORTED;
        } else {
            work->status = g_api->session_control->compact(session->handle, cid,
                                                           &work->compact, &work->diagnostic);
            atomic_store(&session->compact_in_kernel_id, 0);
        }
    } else if (work->kind == WORK_MCP_REFRESH) {
        work->status = g_api->mcp->refresh(work->runtime->handle, &work->generation, &work->diagnostic);
    } else if (work->kind == WORK_MCP_APPLY) {
        work->status = g_api->mcp->apply_configuration(work->runtime->handle, &work->mcp.configuration,
                                                       &work->mcp.report, &work->diagnostic);
    } else if (work->kind == WORK_CATALOG) {
        work->status = g_api->skill->resolve_catalog(work->runtime->handle, &work->query.value, &work->query.handle,
                                                      &work->output, &work->diagnostic);
    } else {
        work->status = work->transfer(work->runtime->handle, view_of(&work->request), &work->output, &work->diagnostic);
    }
    napi_status queued = napi_call_threadsafe_function(completion, work, napi_tsfn_blocking);
    if (queued != napi_ok) session_work_complete(NULL, NULL, NULL, work);
    if (queued != napi_closing) napi_release_threadsafe_function(completion, napi_tsfn_release);
    thread_finished(runtime);
    return THREAD_DONE;
}

static napi_value session_abort_compact(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    uint64_t id;
    if (!get_u64(env, argc < 2 ? NULL : argv[1], "operationId", &id)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->session_control->abort_compact(session->handle, id, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "session_control.abort_compact", status, &diagnostic);
    else g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value start_session_work(napi_env env, napi_callback_info info, const char *operation, work_kind_t kind,
                                     metask_agentcore_json_request_fn_v1 transfer) {
    size_t argc = 2;
    napi_value argv[2], name, promise;
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_work_t *work = calloc(1, sizeof(*work));
    if (!work) {
        throw_status(env, operation, METASK_AGENTCORE_STATUS_OUT_OF_MEMORY, NULL);
        return NULL;
    }
    work->operation = operation;
    work->kind = kind;
    if (kind != WORK_COMPACT) {
        work->transfer = transfer;
        if (kind == WORK_CATALOG) {
            if (!get_catalog_query(env, argv[1], &work->query)) goto fail;
        } else if (kind == WORK_MCP_APPLY) {
            if (!get_mcp_servers(env, argv[1], &work->mcp.configuration, NULL) ||
                !get_required_u64(env, argv[1], "desiredRevision", &work->mcp.configuration.desired_revision)) goto fail;
        } else if (kind == WORK_TRANSFER && !get_string(env, argv[1], &work->request)) goto fail;
        work->runtime = get_runtime(env, argv[0]);
        if (!work->runtime) goto fail;
        if (kind == WORK_MCP_APPLY) {
            for (uint64_t i = 0; i < work->mcp.configuration.server_count; i++) {
                mcp_dispatch_t *dispatch = work->mcp.configuration.servers[i].connector.ctx;
                if (dispatch) {
                    mutex_lock(&dispatch->mutex);
                    dispatch->runtime = work->runtime;
                    mutex_unlock(&dispatch->mutex);
                }
            }
        }
    } else {
        work->session = get_session(env, argv[0]);
        if (!work->session) goto fail;
        work->runtime = work->session->runtime;
        if (work->session->running) {
            throw_status(env, operation, METASK_AGENTCORE_STATUS_BUSY, NULL);
            goto fail;
        }
        if (!get_u64(env, argc < 2 ? NULL : argv[1], "operationId", &work->operation_id)) goto fail;
        work->compact.struct_size = sizeof(work->compact);
    }
    if (napi_create_string_utf8(env, operation, NAPI_AUTO_LENGTH, &name) != napi_ok ||
        napi_create_reference(env, argv[0], 1, &work->owner) != napi_ok ||
        napi_create_threadsafe_function(env, NULL, NULL, name, 0, 1, NULL, NULL, NULL,
                                        session_work_complete, &work->completion) != napi_ok ||
        napi_create_promise(env, &work->deferred, &promise) != napi_ok) {
        throw_status(env, operation, METASK_AGENTCORE_STATUS_INTERNAL_ERROR, NULL);
        goto fail;
    }
    if (kind != WORK_COMPACT) work->runtime->transfers++;
    else {
        atomic_store(&work->session->abort_compact_id, 0);
        atomic_store(&work->session->abort_compact_sent_id, 0);
        atomic_store(&work->session->compact_in_kernel_id, 0);
        work->session->compact_id = work->operation_id;
        work->session->running = 1;
    }
    thread_started(work->runtime);
    if (spawn_detached_thread(session_work_thread, work, 8 * 1024 * 1024)) {
        thread_finished(work->runtime);
        napi_release_threadsafe_function(work->completion, napi_tsfn_abort);
        work->status = METASK_AGENTCORE_STATUS_INTERNAL_ERROR;
        session_work_complete(env, NULL, NULL, work);
    }
    return promise;
fail:
    if (work->completion) napi_release_threadsafe_function(work->completion, napi_tsfn_abort);
    if (work->owner) napi_delete_reference(env, work->owner);
    free_session_work(work);
    return NULL;
}

static napi_value runtime_refresh_mcp(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "mcp.refresh", WORK_MCP_REFRESH, NULL);
}

static napi_value runtime_apply_mcp_configuration(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "mcp.apply_configuration", WORK_MCP_APPLY, NULL);
}

static napi_value session_compact(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "session_control.compact", WORK_COMPACT, NULL);
}

static napi_value skill_resolve_catalog(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "skill.resolve_catalog", WORK_CATALOG, NULL);
}

static napi_value runtime_transcript_import_session(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "transcript.import_session", WORK_TRANSFER, g_api->transcript->import_session);
}

static napi_value runtime_transcript_export_session(napi_env env, napi_callback_info info) {
    return start_session_work(env, info, "transcript.export_session", WORK_TRANSFER, g_api->transcript->export_session);
}

/* sessionSubmit(session, runId, inputId, text) -> receipt sequence */
static napi_value session_submit(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    uint64_t run_id = 0;
    uint64_t input_id = 0;
    owned_t text;
    if (argc < 4) {
        napi_throw_type_error(env, NULL, "expected (session, runId, inputId, text)");
        return NULL;
    }
    if (!get_u64(env, argv[1], "runId", &run_id) || !get_u64(env, argv[2], "inputId", &input_id)) return NULL;
    if (!get_string(env, argv[3], &text)) return NULL;
    metask_agentcore_submitted_input_v1 input;
    memset(&input, 0, sizeof(input));
    input.struct_size = (uint32_t)sizeof(input);
    input.input_id = input_id;
    input.text = view_of(&text);
    metask_agentcore_input_receipt_v1 receipt;
    memset(&receipt, 0, sizeof(receipt));
    receipt.struct_size = (uint32_t)sizeof(receipt);
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session->submit_input(session->handle, run_id, &input, &receipt, &diagnostic);
    free(text.ptr);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.submit_input", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    napi_value value;
    napi_create_uint32(env, receipt.sequence, &value);
    return value;
}

/* Zero a secret copy through volatile stores, which the compiler may not
 * drop as dead before free, then release it. */
static void erase_and_free(owned_t *bytes) {
    volatile uint8_t *cursor = bytes->ptr;
    for (size_t i = 0; cursor != NULL && i < bytes->len; i++) cursor[i] = 0;
    free(bytes->ptr);
    bytes->ptr = NULL;
    bytes->len = 0;
}

/* sessionUpdateCredential(session, apiKey): Revision 25. Runs on the JS
 * thread, which also owns destroy, so an update never races the release. */
static napi_value session_update_credential(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    owned_t credential;
    if (!get_string(env, argv[1], &credential)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session->update_credential(session->handle, view_of(&credential), &diagnostic);
    erase_and_free(&credential);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.update_credential", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_rename_session(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and request are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    const metask_agentcore_session_control_api_v1 *control = g_api->session_control;
    if (!metask_agentcore_table_covers(control->struct_size, offsetof(metask_agentcore_session_control_api_v1, rename_session)) ||
        control->rename_session == NULL) {
        napi_throw_error(env, "UNSUPPORTED", "session.rename_session is unavailable in this library");
        return NULL;
    }
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = control->rename_session(session->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, "session.rename_session", status, &output, &diagnostic);
}

static napi_value session_handoff(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and request are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    const metask_agentcore_session_control_api_v1 *control = g_api->session_control;
    if (!metask_agentcore_table_covers(control->struct_size, offsetof(metask_agentcore_session_control_api_v1, handoff)) ||
        control->handoff == NULL) {
        napi_throw_error(env, "UNSUPPORTED", "session.handoff is unavailable in this library");
        return NULL;
    }
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = control->handoff(session->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, "session.handoff", status, &output, &diagnostic);
}

static napi_value session_set_run_policy(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and policy are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->set_run_policy(session->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, "session.set_run_policy", status, &output, &diagnostic);
}

static napi_value session_set_route(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and route are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->set_route(session->handle, view_of(&request), &output, &diagnostic);
    erase_and_free(&request);
    return json_output(env, "session.set_route", status, &output, &diagnostic);
}

static napi_value session_query(napi_env env, napi_callback_info info, const char *operation,
                                metask_agentcore_session_describe_fn_v1 fn) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    metask_agentcore_owned_bytes_v1 output = {0}, diagnostic = {0};
    uint32_t status = fn(session->handle, &output, &diagnostic);
    return json_output(env, operation, status, &output, &diagnostic);
}

static napi_value session_json_request(napi_env env, napi_callback_info info, const char *operation,
                                       metask_agentcore_session_json_request_fn_v1 fn) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and request are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {0}, diagnostic = {0};
    uint32_t status = fn(session->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, operation, status, &output, &diagnostic);
}

static napi_value team_describe(napi_env env, napi_callback_info info) {
    return session_query(env, info, "team.describe", g_api->team->describe);
}

static napi_value team_poll(napi_env env, napi_callback_info info) {
    return session_query(env, info, "team.poll", g_api->team->poll);
}

static napi_value team_deliver_message(napi_env env, napi_callback_info info) {
    return session_json_request(env, info, "team.deliver_message", g_api->team->deliver_message);
}

static napi_value team_read_inbox(napi_env env, napi_callback_info info) {
    return session_json_request(env, info, "team.read_inbox", g_api->team->read_inbox);
}

static napi_value team_take_spawn(napi_env env, napi_callback_info info) {
    return session_json_request(env, info, "team.take_spawn", g_api->team->take_spawn);
}

static napi_value goal_get(napi_env env, napi_callback_info info) {
    return session_query(env, info, "goal.get", g_api->goal->get);
}

static napi_value goal_set(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    metask_agentcore_goal_set_v1 request = { .struct_size = sizeof(request) };
    owned_t objective;
    if (!session || !get_u64(env, argv[2], "tokenBudget", &request.token_budget) ||
        !get_string(env, argv[1], &objective)) return NULL;
    request.objective = view_of(&objective);
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->goal->set(session->handle, &request, &diagnostic);
    free(objective.ptr);
    if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "goal.set", status, &diagnostic);
    else g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value goal_update(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    metask_agentcore_goal_update_v1 update = { .struct_size = sizeof(update) };
    napi_valuetype type;
    if (napi_typeof(env, argv[3], &type) != napi_ok) return NULL;
    if (type != napi_undefined) {
        if (napi_get_value_uint32(env, argv[3], &update.action_code) != napi_ok) return NULL;
        update.fields |= METASK_AGENTCORE_GOAL_FIELD_ACTION;
    }
    if (napi_typeof(env, argv[2], &type) != napi_ok) return NULL;
    if (type != napi_undefined) {
        if (!get_u64(env, argv[2], "tokenBudget", &update.token_budget)) return NULL;
        update.fields |= METASK_AGENTCORE_GOAL_FIELD_TOKEN_BUDGET;
    }
    owned_t objective = {0};
    if (napi_typeof(env, argv[1], &type) != napi_ok) return NULL;
    if (type != napi_undefined) {
        if (!get_string(env, argv[1], &objective)) return NULL;
        update.objective = view_of(&objective);
        update.fields |= METASK_AGENTCORE_GOAL_FIELD_OBJECTIVE;
    }
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->goal->update(session->handle, &update, &diagnostic);
    free(objective.ptr);
    if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "goal.update", status, &diagnostic);
    else g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value goal_clear(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {0};
    uint32_t status = g_api->goal->clear(session->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "goal.clear", status, &diagnostic);
    else g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_describe(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->describe(session->handle, &output, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        g_api->buffer_release(&output);
        throw_status(env, "session.describe", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    napi_value value;
    napi_create_string_utf8(env, output.ptr ? (const char *)output.ptr : "", (size_t)output.len, &value);
    g_api->buffer_release(&output);
    return value;
}

static napi_value session_append_input(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    metask_agentcore_run_input_v1 input;
    memset(&input, 0, sizeof(input));
    input.struct_size = (uint32_t)sizeof(input);
    run_payload_t payload = {0};
    napi_valuetype type;
    if (argc < 2 || napi_typeof(env, argv[1], &type) != napi_ok) return NULL;
    if (type == napi_string) {
        if (!get_string(env, argv[1], &payload.text)) return NULL;
        input.kind_code = METASK_AGENTCORE_RUN_INPUT_TEXT;
        input.text = view_of(&payload.text);
    } else {
        if (!get_input_parts(env, argv[1], &payload.parts)) return NULL;
        input.kind_code = METASK_AGENTCORE_RUN_INPUT_MULTIMODAL;
        input.parts = payload.parts.parts;
        input.part_count = payload.parts.count;
    }
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->append_input(session->handle, &input, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) throw_status(env, "session.append_input", status, &diagnostic);
    else g_api->buffer_release(&diagnostic);
    free_run_payload(&payload);
    return NULL;
}

typedef struct {
    uint8_t *ptr;
    size_t len;
    size_t capacity;
} checkpoint_output_t;

static uint32_t checkpoint_write(void *ctx, metask_agentcore_bytes_view_v1 bytes) {
    checkpoint_output_t *output = (checkpoint_output_t *)ctx;
    size_t len = (size_t)bytes.len;
    if (len > output->capacity - output->len) {
        size_t capacity = output->capacity == 0 ? 65536 : output->capacity;
        while (capacity - output->len < len) capacity *= 2;
        uint8_t *grown = (uint8_t *)realloc(output->ptr, capacity);
        if (grown == NULL) return METASK_AGENTCORE_CHECKPOINT_IO_FAILED;
        output->ptr = grown;
        output->capacity = capacity;
    }
    if (len != 0) memcpy(output->ptr + output->len, bytes.ptr, len);
    output->len += len;
    return METASK_AGENTCORE_CHECKPOINT_IO_OK;
}

static napi_value session_export(napi_env env, napi_callback_info info, const char *operation,
                                 metask_agentcore_session_export_checkpoint_fn_v1 fn) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    metask_agentcore_checkpoint_limits_v1 limits;
    if (!get_checkpoint_limits(env, argv[1], &limits)) return NULL;
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    checkpoint_output_t output = {0};
    metask_agentcore_checkpoint_sink_v1 sink;
    memset(&sink, 0, sizeof(sink));
    sink.struct_size = (uint32_t)sizeof(sink);
    sink.ctx = &output;
    sink.write = checkpoint_write;
    metask_agentcore_checkpoint_export_config_v1 config;
    memset(&config, 0, sizeof(config));
    config.struct_size = (uint32_t)sizeof(config);
    config.limits = &limits;
    config.sink = &sink;
    metask_agentcore_checkpoint_export_result_v1 exported;
    memset(&exported, 0, sizeof(exported));
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = fn(session->handle, &config, &exported, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        free(output.ptr);
        throw_status(env, operation, status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    char digest[sizeof(exported.digest) * 2 + 1];
    for (size_t i = 0; i < sizeof(exported.digest); ++i) snprintf(digest + i * 2, 3, "%02x", exported.digest[i]);
    napi_value result = NULL, data, value;
    if (napi_create_buffer_copy(env, output.len, output.ptr, NULL, &data) == napi_ok) {
        napi_create_object(env, &result);
        napi_set_named_property(env, result, "data", data);
        napi_create_bigint_uint64(env, exported.checkpoint_generation, &value);
        napi_set_named_property(env, result, "checkpointGeneration", value);
        napi_create_string_utf8(env, digest, NAPI_AUTO_LENGTH, &value);
        napi_set_named_property(env, result, "digest", value);
    }
    free(output.ptr);
    return result;
}

static napi_value session_export_checkpoint(napi_env env, napi_callback_info info) {
    return session_export(env, info, "session.export_checkpoint", g_api->session_control->export_checkpoint);
}

static napi_value session_export_state(napi_env env, napi_callback_info info) {
    const metask_agentcore_session_control_api_v1 *control = g_api->session_control;
    if (!metask_agentcore_table_covers(control->struct_size, offsetof(metask_agentcore_session_control_api_v1, export_state)) ||
        control->export_state == NULL) {
        napi_throw_error(env, NULL, "full-state export is unavailable in this library");
        return NULL;
    }
    return session_export(env, info, "session.export_state", control->export_state);
}

static napi_value session_poll_events(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->poll_events(session->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.poll_events", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value session_stop_background(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    if (atomic_load(&session->constraint_owners) != 0) {
        napi_throw_error(env, "BUSY", "leased request callbacks require the async lifecycle method"); return NULL;
    }
    if (session->lifecycle_active) {
        napi_throw_error(env, "BUSY", "a lifecycle call is still running on this session"); return NULL;
    }
    if (session->running) {
        napi_throw_error(env, "BUSY", "cannot stop background jobs while a Run is active");
        return NULL;
    }
    if (refuse_inside_handler(env, session->handle)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->jobs->stop_all(session->handle, &diagnostic);
    session_set_closing(session->runtime, session, 0);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "jobs.stop_all", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    napi_value result;
    napi_get_undefined(env, &result);
    return result;
}

static napi_value session_list(napi_env env, napi_callback_info info, bool tasks) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    const uint8_t request[] = "{}";
    metask_agentcore_bytes_view_v1 view = {request, 2};
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    metask_agentcore_session_json_request_fn_v1 slot = tasks ? g_api->jobs->list_tasks : g_api->jobs->list;
    uint32_t status = slot(session->handle, view, &output, &diagnostic);
    return json_output(env, tasks ? "jobs.list_tasks" : "jobs.list", status, &output, &diagnostic);
}

static napi_value session_list_tasks(napi_env env, napi_callback_info info) {
    return session_list(env, info, true);
}

static napi_value session_list_jobs(napi_env env, napi_callback_info info) {
    return session_list(env, info, false);
}

static napi_value session_abort_teamwork_interview(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    if (argc != 2) { napi_throw_type_error(env, NULL, "session and request are required"); return NULL; }
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    owned_t request;
    if (!get_string(env, argv[1], &request)) return NULL;
    metask_agentcore_owned_bytes_v1 output = {NULL, 0}, diagnostic = {NULL, 0};
    uint32_t status = g_api->teamwork->abort_interview(session->handle, view_of(&request), &output, &diagnostic);
    free(request.ptr);
    return json_output(env, "teamwork.abort_interview", status, &output, &diagnostic);
}

static napi_value session_set_model(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    owned_t model;
    if (!get_string(env, argv[1], &model)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->set_model(session->handle, view_of(&model), &diagnostic);
    free(model.ptr);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.set_model", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_set_prompt_profile(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    napi_valuetype type;
    prompt_profile_t profile = {0};
    if (napi_typeof(env, argv[1], &type) != napi_ok) return NULL;
    if (type != napi_null && !get_prompt_profile(env, argv[1], &profile)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->set_prompt_profile(
        session->handle, type == napi_null ? NULL : &profile.value, &diagnostic);
    free_prompt_profile(&profile);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.set_prompt_profile", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_set_permission_mode(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    uint32_t mode = 0;
    napi_get_value_uint32(env, argv[1], &mode);
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->update_permission_mode(session->handle, mode, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.update_permission_mode", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

/* sessionRewindToUserMessage(session, position): index.js has checked that
 * position is a safe integer >= 1. */
static napi_value session_rewind_to_user_message(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    int64_t position = 0;
    if (napi_get_value_int64(env, argv[1], &position) != napi_ok || position < 1) {
        napi_throw_type_error(env, NULL, "position must be a positive integer");
        return NULL;
    }
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session_control->rewind_to_user_message(session->handle, (uint64_t)position, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.rewind_to_user_message", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    return NULL;
}

static napi_value session_destroy(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    session_t *session = get_session(env, argv[0]);
    if (session == NULL) return NULL;
    if (atomic_load(&session->constraint_owners) != 0) {
        napi_throw_error(env, "BUSY", "leased request callbacks require the async lifecycle method"); return NULL;
    }

    if (session->lifecycle_active) {
        napi_throw_error(env, "BUSY", "a lifecycle call is still running on this session"); return NULL;
    }
    if (session->running) {
        napi_throw_error(env, "BUSY", "cannot close a session while a Run is active");
        return NULL;
    }
    if (refuse_inside_handler(env, session->handle)) return NULL;
    metask_agentcore_owned_bytes_v1 diagnostic = {NULL, 0};
    uint32_t status = g_api->session->destroy(session->handle, &diagnostic);
    if (status != METASK_AGENTCORE_STATUS_OK) {
        throw_status(env, "session.destroy", status, &diagnostic);
        return NULL;
    }
    g_api->buffer_release(&diagnostic);
    session_unregister(session->runtime, session);
    session->destroyed = 1;
    session->handle = NULL;
    session_release_dispatch(env, session, napi_tsfn_release);
    return NULL;
}

typedef struct {
    session_t *session;
    int destroy;
    uint32_t status;
    metask_agentcore_owned_bytes_v1 diagnostic;
    napi_deferred deferred;
    napi_async_work work;
    napi_ref owner;
} lifecycle_work_t;

static void lifecycle_execute(napi_env env, void *raw) {
    (void)env;
    lifecycle_work_t *work = (lifecycle_work_t *)raw;
    work->status = work->destroy
        ? g_api->session->destroy(work->session->handle, &work->diagnostic)
        : g_api->jobs->stop_all(work->session->handle, &work->diagnostic);
}

static void lifecycle_complete(napi_env env, napi_status completion, void *raw) {
    lifecycle_work_t *work = (lifecycle_work_t *)raw;
    work->session->running = 0;
    work->session->lifecycle_active = 0;
    if (!work->destroy) session_set_closing(work->session->runtime, work->session, 0);
    if (completion == napi_ok && work->status == METASK_AGENTCORE_STATUS_OK) {
        if (work->destroy) {
            session_unregister(work->session->runtime, work->session);
            work->session->destroyed = 1;
            work->session->handle = NULL;
            session_release_dispatch(env, work->session, napi_tsfn_release);
        }
        napi_value value;
        napi_get_undefined(env, &value);
        napi_resolve_deferred(env, work->deferred, value);
        g_api->buffer_release(&work->diagnostic);
    } else {
        if (completion != napi_ok) work->status = METASK_AGENTCORE_STATUS_INTERNAL_ERROR;
        throw_status(env, work->destroy ? "session.destroy" : "jobs.stop_all", work->status, &work->diagnostic);
        napi_value error;
        napi_get_and_clear_last_exception(env, &error);
        napi_reject_deferred(env, work->deferred, error);
    }
    napi_delete_reference(env, work->owner);
    napi_delete_async_work(env, work->work);
    free(work);
}

static napi_value session_lifecycle_async(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    void *mode = NULL;
    napi_get_cb_info(env, info, &argc, argv, NULL, &mode);
    session_t *session = get_session(env, argv[0]);
    if (!session) return NULL;
    if (session->running) { napi_throw_error(env,"BUSY","a Session operation is already active"); return NULL; }
    lifecycle_work_t *work = calloc(1,sizeof(*work));
    if (!work) { napi_throw_error(env,NULL,"out of memory"); return NULL; }
    work->session = session;
    work->destroy = mode != NULL;
    work->status = METASK_AGENTCORE_STATUS_INTERNAL_ERROR;
    napi_value promise, name;
    napi_create_string_utf8(env,"AgentCore lifecycle",NAPI_AUTO_LENGTH,&name);
    napi_create_promise(env,&work->deferred,&promise);
    napi_create_reference(env,argv[0],1,&work->owner);
    if (napi_create_async_work(env,NULL,name,lifecycle_execute,lifecycle_complete,work,&work->work) != napi_ok || napi_queue_async_work(env,work->work) != napi_ok) {
        if (work->work) napi_delete_async_work(env,work->work);
        napi_delete_reference(env,work->owner);
        free(work); napi_throw_error(env,NULL,"cannot queue Session lifecycle work"); return NULL;
    }
    session->running = 1;
    session->lifecycle_active = 1;
    return promise;
}

static napi_value complete_call(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    void *data = NULL;
    uint32_t status = 0, media = 0;
    owned_t text;
    if (argc < 3 || napi_get_value_external(env, argv[0], &data) != napi_ok || data == NULL ||
        (argc == 4 && napi_get_value_uint32(env, argv[3], &media) != napi_ok) ||
        napi_get_value_uint32(env, argv[1], &status) != napi_ok || !get_string(env, argv[2], &text)) {
        napi_throw_type_error(env, NULL, "invalid completion");
        return NULL;
    }
    pending_finish_media((pending_t *)data, status, text, media);
    return NULL;
}

/* load(path) -> ABI revision */
static const char *missing_operation(const metask_agentcore_api_v1 *api) {
    if (!api || (uintptr_t)api % sizeof(void *) || api->struct_size != sizeof(*api) ||
        api->abi_version != METASK_AGENTCORE_ABI_V1 || api->abi_revision != METASK_AGENTCORE_ABI_REVISION) return NULL;
    const metask_agentcore_skill_api_v1 *skill = api->skill;
    const metask_agentcore_goal_api_v1 *goal = api->goal;
    const metask_agentcore_mcp_api_v1 *mcp = api->mcp;
    const metask_agentcore_team_api_v1 *team = api->team;
    if ((uintptr_t)team % sizeof(void *)) return NULL;
    if (!team || team->struct_size < sizeof(*team) || !team->describe || !team->poll || !team->deliver_message ||
        !team->read_inbox || !team->take_spawn) return "the library lacks a required Team operation";
    if ((uintptr_t)mcp % sizeof(void *)) return NULL;
    if (!mcp || mcp->struct_size < sizeof(*mcp) || !mcp->refresh || !mcp->apply_configuration ||
        !mcp->update_selection || !mcp->describe) return "the library lacks a required MCP operation";
    if ((uintptr_t)skill % sizeof(void *) || (uintptr_t)goal % sizeof(void *)) return NULL;
    if (!skill || skill->struct_size < sizeof(*skill) || !skill->resolve_catalog || !skill->release_catalog ||
        !skill->bind_policy || !skill->set_overrides) return "the library lacks a required Skill operation";
    if (!goal || goal->struct_size < sizeof(*goal) || !goal->get || !goal->set || !goal->update || !goal->clear)
        return "the library lacks a required Goal operation";
    return NULL;
}

static napi_value load_library(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1];
    napi_get_cb_info(env, info, &argc, argv, NULL, NULL);
    const metask_agentcore_api_v1 *api = loaded_api();
    if (api == NULL) {
        owned_t path;
        if (!get_string(env, argv[0], &path)) return NULL;
        if (path.ptr == NULL) {
            napi_throw_type_error(env, NULL, "library path required");
            return NULL;
        }
        mutex_lock(&g_api_mutex);
        api = loaded_api();
        if (api == NULL) {
            char error[512];
            library_t library = open_library((const char *)path.ptr, error, sizeof error);
            free(path.ptr);
            if (library == NULL) {
                mutex_unlock(&g_api_mutex);
                napi_throw_error(env, "LOAD_FAILED", error);
                return NULL;
            }
            const void *(*get_api)(uint32_t) = (const void *(*)(uint32_t))library_symbol(library, "metask_agentcore_get_api");
            if (get_api == NULL) {
                close_library(library);
                mutex_unlock(&g_api_mutex);
                napi_throw_error(env, "LOAD_FAILED", "metask_agentcore_get_api not exported");
                return NULL;
            }
            const metask_agentcore_api_v1 *candidate = (const metask_agentcore_api_v1 *)get_api(METASK_AGENTCORE_ABI_V1_EXTENSIONS);
            if (candidate == NULL) candidate = (const metask_agentcore_api_v1 *)get_api(METASK_AGENTCORE_ABI_V1);
            if (!metask_agentcore_api_v1_is_compatible(candidate)) {
                const char *missing = missing_operation(candidate);
                close_library(library);
                mutex_unlock(&g_api_mutex);
                if (missing) {
                    napi_throw_error(env, "UNSUPPORTED", missing);
                    return NULL;
                }
                char message[96];
                snprintf(message, sizeof message,
                         "library does not provide AgentCore ABI v1 revision %u with the expected layout",
                         (unsigned)METASK_AGENTCORE_ABI_REVISION);
                napi_throw_error(env, "ABI_MISMATCH", message);
                return NULL;
            }
            atomic_store_explicit(&g_api_ptr, candidate, memory_order_release);
            api = candidate;
        } else {
            free(path.ptr);
        }
        mutex_unlock(&g_api_mutex);
    }
    napi_value value;
    napi_create_uint32(env, api->abi_revision, &value);
    return value;
}

#define EXPORT(name, function)                                              \
    do {                                                                    \
        napi_value fn;                                                      \
        napi_create_function(env, name, NAPI_AUTO_LENGTH, function, NULL, &fn); \
        napi_set_named_property(env, exports, name, fn);                    \
    } while (0)

NAPI_MODULE_INIT() {
#ifdef _WIN32
    if (!load_host_api()) return NULL;
#endif
    mcp_js_env = env;
    EXPORT("load", load_library);
    EXPORT("runtimeCreate", runtime_create);
    EXPORT("runtimeCheckClose", runtime_check_close);
    EXPORT("runtimeDestroy", runtime_destroy);
    EXPORT("skillResolveCatalog", skill_resolve_catalog);
    EXPORT("skillReleaseCatalog", skill_release_catalog);
    EXPORT("skillBindPolicy", skill_bind_policy);
    EXPORT("skillSetOverrides", skill_set_overrides);
    EXPORT("goalGet", goal_get);
    EXPORT("goalSet", goal_set);
    EXPORT("goalUpdate", goal_update);
    EXPORT("goalClear", goal_clear);
    EXPORT("teamDescribe", team_describe);
    EXPORT("teamPoll", team_poll);
    EXPORT("teamDeliverMessage", team_deliver_message);
    EXPORT("teamReadInbox", team_read_inbox);
    EXPORT("teamTakeSpawn", team_take_spawn);
    EXPORT("runtimeConnectConfigured", runtime_connect_configured);
    EXPORT("runtimeDescribeMcp", runtime_describe_mcp);
    EXPORT("runtimeRefreshMcp", runtime_refresh_mcp);
    EXPORT("runtimeApplyMcpConfiguration", runtime_apply_mcp_configuration);
    EXPORT("sessionUpdateMcpSelection", session_update_mcp_selection);
    EXPORT("completeMcp", complete_mcp);
    EXPORT("writeMcp", write_mcp);
    EXPORT("writeHost", write_host);
    EXPORT("runtimeTranscriptListSessions", runtime_transcript_list_sessions);
    EXPORT("runtimeTranscriptReadMessages", runtime_transcript_read_messages);
    EXPORT("runtimeTranscriptImportSession", runtime_transcript_import_session);
    EXPORT("runtimeTranscriptExportSession", runtime_transcript_export_session);
    EXPORT("runtimeTranscriptImportProgress", runtime_transcript_import_progress);
    EXPORT("runtimeTranscriptResolveSessionId", runtime_transcript_resolve_session_id);
    EXPORT("runtimeTranscriptRenameSession", runtime_transcript_rename_session);
    EXPORT("runtimeTranscriptSetArchived", runtime_transcript_set_archived);
    EXPORT("runtimeTranscriptMigrateSessions", runtime_transcript_migrate_sessions);
    EXPORT("runtimeTranscriptSessionOccupancy", runtime_transcript_session_occupancy);
    EXPORT("runtimeTranscriptDeleteSession", runtime_transcript_delete_session);
    EXPORT("runtimeTranscriptRequestHandoff", runtime_transcript_request_handoff);
    EXPORT("runtimeDescribeDirectories", runtime_describe_directories);
    EXPORT("sessionCreate", session_create);
    EXPORT("sessionRun", session_run);
    EXPORT("sessionAbort", session_abort);
    EXPORT("sessionAbortShell", session_abort_shell);
    EXPORT("sessionTableTails", session_table_tails);
    EXPORT("transcriptTableHasImportProgress", transcript_table_has_import_progress);
    EXPORT("sessionSubmit", session_submit);
    EXPORT("sessionCompact", session_compact);
    EXPORT("sessionAbortCompact", session_abort_compact);
    EXPORT("sessionUpdatePermissionRules", session_update_permission_rules);
    EXPORT("sessionUpdateCredential", session_update_credential);
    EXPORT("sessionDescribe", session_describe);
    EXPORT("sessionRenameSession", session_rename_session);
    EXPORT("sessionHandoff", session_handoff);
    EXPORT("sessionSetRunPolicy", session_set_run_policy);
    EXPORT("sessionSetRoute", session_set_route);
    EXPORT("sessionAbortTeamworkInterview", session_abort_teamwork_interview);
    EXPORT("sessionListJobs", session_list_jobs);
    EXPORT("sessionListTasks", session_list_tasks);
    EXPORT("sessionStopBackground", session_stop_background);
    EXPORT("sessionPollEvents", session_poll_events);
    EXPORT("sessionAppendInput", session_append_input);
    EXPORT("sessionExportCheckpoint", session_export_checkpoint);
    EXPORT("sessionExportState", session_export_state);
    EXPORT("sessionSetModel", session_set_model);
    EXPORT("sessionSetPermissionMode", session_set_permission_mode);
    EXPORT("sessionSetPromptProfile", session_set_prompt_profile);
    EXPORT("sessionRewindToUserMessage", session_rewind_to_user_message);
    EXPORT("sessionDestroy", session_destroy);
    napi_value lifecycle;
    napi_create_function(env,"sessionDestroyAsync",NAPI_AUTO_LENGTH,session_lifecycle_async,(void *)1,&lifecycle);
    napi_set_named_property(env,exports,"sessionDestroyAsync",lifecycle);
    napi_create_function(env,"sessionStopBackgroundAsync",NAPI_AUTO_LENGTH,session_lifecycle_async,NULL,&lifecycle);
    napi_set_named_property(env,exports,"sessionStopBackgroundAsync",lifecycle);

    EXPORT("completeCall", complete_call);
    napi_value revision;
    napi_create_uint32(env, METASK_AGENTCORE_ABI_REVISION, &revision);
    napi_set_named_property(env, exports, "abiRevision", revision);
    return exports;
}
