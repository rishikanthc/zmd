/*
 * zmd_template — the knap template language (variables, filters, logic) that
 * turns data into Markdown. Link it from the same library as zmd.h.
 *
 *   ZmdTplEngine *e = zmd_tpl_engine_new();
 *   ZmdTplResult *r = NULL;
 *   int rc = zmd_tpl_render(e, tpl, tpl_len, "{\"title\":\"hi\"}", 14, 0, NULL, NULL, &r);
 *   if (rc == ZMD_TPL_OK && r->error_count == 0) use(r->output, r->output_len);
 *   zmd_tpl_result_free(r);
 *   zmd_tpl_engine_free(e);
 *
 * Template problems (syntax, unknown filters, runtime errors) are not API
 * failures: they come back in `errors`, with line/column, like the CLI prints
 * them. Warnings never prevent output.
 *
 * Threading: an engine may be used by several threads at once for rendering
 * (it is read-only once configured); configure it before sharing.
 * Memory: results own their strings; release with zmd_tpl_result_free.
 */
#ifndef ZMD_TEMPLATE_H
#define ZMD_TEMPLATE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZMD_TPL_OK        0
#define ZMD_TPL_ENOMEM   (-1)
#define ZMD_TPL_EINVAL   (-3)
#define ZMD_TPL_EBADJSON (-4) /* variables text is not a JSON object */

typedef struct ZmdTplEngine ZmdTplEngine;

typedef struct ZmdTplDiagnostic {
    const char *message; size_t message_len; /* not NUL-terminated */
    uint32_t line, column;                   /* 1-based; columns count UTF-16 units */
    const char *code;                        /* "PARSE_ERROR", "UNKNOWN_FILTER", ... (static) */
    const char *filter; size_t filter_len;   /* warnings only */
} ZmdTplDiagnostic;

typedef struct ZmdTplResult {
    const char *output; size_t output_len;
    const ZmdTplDiagnostic *errors; size_t error_count;
    const ZmdTplDiagnostic *warnings; size_t warning_count;
    void *priv_;
} ZmdTplResult;

/* Zero fields keep the defaults (1e6 template chars, 5e6 output bytes, ...). */
typedef struct ZmdTplLimits {
    uint64_t max_template_length, max_output_length, max_value_length, max_operations, max_depth;
} ZmdTplLimits;

/*
 * Host hook for names missing from the variables. Return 0 and set
 * (*json, *len) to a malloc'd JSON value; 1 for "undefined"; a negative value
 * with a malloc'd UTF-8 message to report a RESOLVE_ERROR. The library frees *json.
 */
typedef int (*ZmdTplResolver)(void *user, const char *name, size_t name_len, char **json, size_t *len);

/*
 * Custom filters. Handle for one filter invocation; valid only during the callback.
 */
typedef struct ZmdTplFilterCall ZmdTplFilterCall;

/* Custom filter results (the callback's return value). */
#define ZMD_TPL_FILTER_STRING 0    /* *out is the result string */
#define ZMD_TPL_FILTER_JSON   1    /* *out is JSON text, used as a typed value */
#define ZMD_TPL_FILTER_ERROR  (-1) /* *out is a message: FILTER_ERROR "Filter \"name\" failed: <message>" */

/*
 * A custom filter, as in knap's `createEngine({ filters })`. `value` is the
 * filter's input serialised to a string the same way built-in filters see it
 * (arrays and objects as JSON); `param` is the raw parameter text exactly as
 * knap passes it to filters (string arguments keep their quotes, so
 * `shout:"?"` gives `"?"` and `slice:1,2` gives `1,2`), or NULL when the
 * filter has none. Set (*out, *out_len) to a malloc'd buffer (the
 * library frees it; leaving *out NULL means empty) and return one of the
 * ZMD_TPL_FILTER_* codes. Any other return value is treated as an error.
 * Callbacks may run on several threads at once if the engine is shared.
 */
typedef int (*ZmdTplFilter)(void *user, ZmdTplFilterCall *call,
                            const char *value, size_t value_len,
                            const char *param, size_t param_len,
                            char **out, size_t *out_len);

ZmdTplEngine *zmd_tpl_engine_new(void);
void zmd_tpl_engine_free(ZmdTplEngine *);
/* 0 = default for a field. ZMD_TPL_EINVAL (limits unchanged) if one is out of
 * range: above 2^53, or max_depth above 256. */
int zmd_tpl_engine_set_limits(ZmdTplEngine *, const ZmdTplLimits *);
/* Non-zero (default): split/replace may use regular expressions. */
void zmd_tpl_engine_set_allow_regex(ZmdTplEngine *, int allow);

/*
 * Register a custom filter, replacing any filter (built-in or custom) with the
 * same name. The name must be usable in a template: [A-Za-z_@][A-Za-z0-9_@.-]*.
 * `user` is passed to every call and must stay valid until the engine is freed.
 * Configure before sharing the engine between threads. ZMD_TPL_EINVAL on a bad name.
 */
int zmd_tpl_engine_add_filter(ZmdTplEngine *, const char *name, size_t name_len,
                              ZmdTplFilter fn, void *user);

/* Inside a filter callback: the input before serialisation, as JSON text owned
 * by the library (NULL when the value is undefined). */
const char *zmd_tpl_filter_raw_value(ZmdTplFilterCall *, size_t *len);
/* Inside a filter callback: the evaluated arguments before they were joined
 * into `param`, as a JSON array owned by the library (`shout:"?", 2` gives
 * `["?",2]`; `[]` when there are none). */
const char *zmd_tpl_filter_raw_arguments(ZmdTplFilterCall *, size_t *len);
/* Inside a filter callback: report a FILTER_WARNING (the message is copied). */
int zmd_tpl_filter_warn(ZmdTplFilterCall *, const char *message, size_t len);

/* Render. vars_json: a JSON object (NULL/empty for none). resolver may be NULL. */
int zmd_tpl_render(const ZmdTplEngine *, const char *tpl, size_t tpl_len,
                   const char *vars_json, size_t vars_len, int trim_output,
                   ZmdTplResolver resolver, void *resolver_user, ZmdTplResult **out);

/* Static checks only: syntax, filter names, literal filter arguments. */
int zmd_tpl_validate(const ZmdTplEngine *, const char *tpl, size_t tpl_len, ZmdTplResult **out);

void zmd_tpl_result_free(ZmdTplResult *);

#ifdef __cplusplus
}
#endif
#endif
