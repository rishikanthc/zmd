// C ABI test for the template engine (include/zmd_template.h).
#include "zmd_template.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); failures++; } } while (0)

static int resolver(void *user, const char *name, size_t name_len, char **json, size_t *len) {
    (void)user;
    const char *value = NULL;
    if (name_len == 4 && memcmp(name, "host", 4) == 0) value = "\"from host\"";
    else if (name_len == 4 && memcmp(name, "boom", 4) == 0) {
        const char *msg = "denied";
        *json = malloc(strlen(msg));
        memcpy(*json, msg, strlen(msg));
        *len = strlen(msg);
        return -1;
    } else return 1;
    *json = malloc(strlen(value));
    memcpy(*json, value, strlen(value));
    *len = strlen(value);
    return 0;
}

static void set_out(const char *s, char **out, size_t *out_len) {
    size_t n = strlen(s);
    *out = malloc(n ? n : 1);
    memcpy(*out, s, n);
    *out_len = n;
}

// shout: upper-cases ASCII and appends the parameter (or "!").
static int shout(void *user, ZmdTplFilterCall *call, const char *value, size_t value_len,
                 const char *param, size_t param_len, char **out, size_t *out_len) {
    (void)call;
    int *calls = user;
    (*calls)++;
    size_t extra = param ? param_len : 1;
    char *buf = malloc(value_len + extra + 1);
    for (size_t i = 0; i < value_len; i++) buf[i] = (value[i] >= 'a' && value[i] <= 'z') ? value[i] - 32 : value[i];
    if (param) memcpy(buf + value_len, param, param_len); else buf[value_len] = '!';
    *out = buf;
    *out_len = value_len + extra;
    return ZMD_TPL_FILTER_STRING;
}

// args: echoes the evaluated arguments.
static int args(void *user, ZmdTplFilterCall *call, const char *value, size_t value_len,
                const char *param, size_t param_len, char **out, size_t *out_len) {
    (void)user; (void)value; (void)value_len; (void)param; (void)param_len;
    size_t n = 0;
    const char *raw = zmd_tpl_filter_raw_arguments(call, &n);
    char buf[64];
    snprintf(buf, sizeof buf, "%.*s", (int)n, raw ? raw : "");
    set_out(buf, out, out_len);
    return ZMD_TPL_FILTER_STRING;
}

// pair: returns a typed array, so later filters see an array.
static int pair(void *user, ZmdTplFilterCall *call, const char *value, size_t value_len,
                const char *param, size_t param_len, char **out, size_t *out_len) {
    (void)user; (void)call; (void)value; (void)value_len; (void)param; (void)param_len;
    set_out("[\"a\",\"b\"]", out, out_len);
    return ZMD_TPL_FILTER_JSON;
}

// fails: reports an error.
static int fails(void *user, ZmdTplFilterCall *call, const char *value, size_t value_len,
                 const char *param, size_t param_len, char **out, size_t *out_len) {
    (void)user; (void)call; (void)value; (void)value_len; (void)param; (void)param_len;
    set_out("nope", out, out_len);
    return ZMD_TPL_FILTER_ERROR;
}

// rawkind: echoes the raw value's JSON and warns once.
static int rawkind(void *user, ZmdTplFilterCall *call, const char *value, size_t value_len,
                   const char *param, size_t param_len, char **out, size_t *out_len) {
    (void)user; (void)value; (void)value_len; (void)param; (void)param_len;
    size_t n = 0;
    const char *raw = zmd_tpl_filter_raw_value(call, &n);
    zmd_tpl_filter_warn(call, "careful", 7);
    char buf[64];
    snprintf(buf, sizeof buf, "%.*s", raw ? (int)n : 4, raw ? raw : "none");
    set_out(buf, out, out_len);
    return ZMD_TPL_FILTER_STRING;
}

static int render_eq(ZmdTplEngine *e, const char *tpl, const char *vars, const char *want) {
    ZmdTplResult *r = NULL;
    int ok = zmd_tpl_render(e, tpl, strlen(tpl), vars, vars ? strlen(vars) : 0, 0, NULL, NULL, &r) == ZMD_TPL_OK
        && r->error_count == 0 && r->output_len == strlen(want) && memcmp(r->output, want, r->output_len) == 0;
    if (!ok && r) fprintf(stderr, "  got %.*s (%zu errors)\n", (int)r->output_len, r->output, r->error_count);
    zmd_tpl_result_free(r);
    return ok;
}

int main(void) {
    ZmdTplEngine *e = zmd_tpl_engine_new();
    CHECK(e != NULL);

    const char *tpl = "Hello {{ name }}! {% if n > 1 %}many{% else %}few{% endif %}";
    const char *vars = "{\"name\":\"Ann\",\"n\":3}";
    ZmdTplResult *r = NULL;
    CHECK(zmd_tpl_render(e, tpl, strlen(tpl), vars, strlen(vars), 0, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 0 && r->output_len == strlen("Hello Ann! many"));
    CHECK(r && memcmp(r->output, "Hello Ann! many", r->output_len) == 0);
    zmd_tpl_result_free(r);

    // Template errors come back in the result with positions.
    const char *bad = "{{ name ";
    CHECK(zmd_tpl_render(e, bad, strlen(bad), NULL, 0, 0, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count > 0 && strcmp(r->errors[0].code, "PARSE_ERROR") == 0 && r->errors[0].line == 1);
    zmd_tpl_result_free(r);

    // Unknown filters are reported statically.
    const char *unk = "{{ x | definitelynotafilter }}";
    CHECK(zmd_tpl_validate(e, unk, strlen(unk), &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 1 && strcmp(r->errors[0].code, "UNKNOWN_FILTER") == 0);
    zmd_tpl_result_free(r);

    // Host resolver for missing names.
    const char *rt = "{{ host }}|{{ nothere }}";
    CHECK(zmd_tpl_render(e, rt, strlen(rt), NULL, 0, 0, resolver, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 0 && r->output_len == strlen("from host|") && memcmp(r->output, "from host|", r->output_len) == 0);
    zmd_tpl_result_free(r);

    const char *boom = "{{ boom }}";
    CHECK(zmd_tpl_render(e, boom, strlen(boom), NULL, 0, 0, resolver, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 1 && strcmp(r->errors[0].code, "RESOLVE_ERROR") == 0);
    zmd_tpl_result_free(r);

    // Invalid variables are an API-level failure.
    CHECK(zmd_tpl_render(e, "x", 1, "[1]", 3, 0, NULL, NULL, &r) == ZMD_TPL_EBADJSON && r == NULL);
    CHECK(zmd_tpl_render(e, "x", 1, "{oops", 5, 0, NULL, NULL, &r) == ZMD_TPL_EBADJSON && r == NULL);

    // Limits.
    ZmdTplLimits lim = {0};
    lim.max_output_length = 5;
    CHECK(zmd_tpl_engine_set_limits(e, &lim) == ZMD_TPL_OK);
    CHECK(zmd_tpl_render(e, "0123456789", 10, NULL, 0, 0, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 1 && strcmp(r->errors[0].code, "LIMIT_EXCEEDED") == 0);
    zmd_tpl_result_free(r);

    // trim_output
    lim.max_output_length = 0;
    zmd_tpl_engine_set_limits(e, &lim);
    CHECK(zmd_tpl_render(e, "  x  ", 5, NULL, 0, 1, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->output_len == 1 && r->output[0] == 'x');
    zmd_tpl_result_free(r);

    // Custom filters.
    int calls = 0;
    CHECK(zmd_tpl_engine_add_filter(e, "shout", 5, shout, &calls) == ZMD_TPL_OK);
    CHECK(zmd_tpl_engine_add_filter(e, "pair", 4, pair, NULL) == ZMD_TPL_OK);
    CHECK(zmd_tpl_engine_add_filter(e, "fails", 5, fails, NULL) == ZMD_TPL_OK);
    CHECK(zmd_tpl_engine_add_filter(e, "rawkind", 7, rawkind, NULL) == ZMD_TPL_OK);
    CHECK(render_eq(e, "{{ name | shout }} {{ name | shout:\"?\" }}", "{\"name\":\"ann\"}", "ANN! ANN\"?\""));
    CHECK(calls == 2);
    CHECK(zmd_tpl_engine_add_filter(e, "args", 4, args, NULL) == ZMD_TPL_OK);
    CHECK(render_eq(e, "{{ x | args:(\"?\", n, 1.5) }}|{{ x | args }}", "{\"n\":[2]}", "[\"?\",[2],1.5]|[]"));
    CHECK(render_eq(e, "{{ x | pair | join:\"+\" }} {{ x | pair | length }}", NULL, "a+b 2"));
    CHECK(render_eq(e, "{{ n | rawkind }}|{{ nothing | rawkind }}", "{\"n\":[1,2]}", "[1,2]|none"));
    CHECK(zmd_tpl_render(e, "{{ n | rawkind }}", 17, NULL, 0, 0, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->warning_count == 1 && strcmp(r->warnings[0].code, "FILTER_WARNING") == 0
          && r->warnings[0].filter_len == 7 && memcmp(r->warnings[0].message, "careful", 7) == 0);
    zmd_tpl_result_free(r);
    const char *ft = "x\n{{ a | fails }}";
    CHECK(zmd_tpl_render(e, ft, strlen(ft), NULL, 0, 0, NULL, NULL, &r) == ZMD_TPL_OK);
    CHECK(r && r->error_count == 1 && strcmp(r->errors[0].code, "FILTER_ERROR") == 0 && r->errors[0].line == 2);
    CHECK(r && r->error_count == 1 && r->errors[0].message_len == strlen("Filter \"fails\" failed: nope")
          && memcmp(r->errors[0].message, "Filter \"fails\" failed: nope", r->errors[0].message_len) == 0);
    zmd_tpl_result_free(r);
    // Custom names pass static validation; bad names are rejected.
    const char *vt = "{{ a | shout | pair }}";
    CHECK(zmd_tpl_validate(e, vt, strlen(vt), &r) == ZMD_TPL_OK && r && r->error_count == 0);
    zmd_tpl_result_free(r);
    CHECK(zmd_tpl_engine_add_filter(e, "", 0, shout, NULL) == ZMD_TPL_EINVAL);
    CHECK(zmd_tpl_engine_add_filter(e, "9x", 2, shout, NULL) == ZMD_TPL_EINVAL);
    CHECK(zmd_tpl_engine_add_filter(e, "a b", 3, shout, NULL) == ZMD_TPL_EINVAL);
    CHECK(zmd_tpl_engine_add_filter(e, "ok", 2, NULL, NULL) == ZMD_TPL_EINVAL);
    // Overriding a built-in.
    CHECK(render_eq(e, "{{ \"ab\" | upper }}", NULL, "AB"));
    CHECK(zmd_tpl_engine_add_filter(e, "upper", 5, pair, NULL) == ZMD_TPL_OK);
    CHECK(render_eq(e, "{{ \"ab\" | upper | join }}", NULL, "a,b"));

    zmd_tpl_engine_free(e);
    if (failures) return 1;
    puts("c_tpl_test: ok");
    return 0;
}
