/* mc2dbd principal binding — header parsing and validation.
 *
 * Everything here runs BEFORE any SQL: a malformed header is a
 * JSON-RPC -32602 and never reaches the database. The rules mirror
 * the python API's app/principal.py so the two front doors agree. */

#include "principal.h"

#include <ctype.h>
#include <strings.h>

void mc2dbd_principal_init(mc2dbd_principal *p)
{
    memset(p, 0, sizeof *p);
}

void mc2dbd_principal_free(mc2dbd_principal *p)
{
    if (!p) return;
    free(p->ref);
    if (p->scopes) json_decref(p->scopes);
    memset(p, 0, sizeof *p);
}

static void set_err(char *buf, size_t sz, const char *msg)
{
    if (buf && sz) snprintf(buf, sz, "%s", msg);
}

/* Trim leading/trailing ASCII whitespace into a fresh buffer. */
static char *trim_dup(const char *s)
{
    if (!s) return NULL;
    while (*s && isspace((unsigned char)*s)) s++;
    size_t n = strlen(s);
    while (n && isspace((unsigned char)s[n-1])) n--;
    char *out = malloc(n + 1);
    if (!out) return NULL;
    memcpy(out, s, n);
    out[n] = 0;
    return out;
}

/* ^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,119}$ — the CHECK on malu$principal. */
bool mc2dbd_principal_ref_valid(const char *ref)
{
    if (!ref || !*ref) return false;
    size_t n = strlen(ref);
    if (n > MC2DBD_PRINCIPAL_REF_MAX) return false;
    if (!isalnum((unsigned char)ref[0])) return false;
    for (size_t i = 1; i < n; i++) {
        unsigned char c = (unsigned char)ref[i];
        if (isalnum(c) || c == ':' || c == '_' || c == '.' || c == '@' || c == '-')
            continue;
        return false;
    }
    return true;
}

/* ^[^\s,\[\]"'][^,\[\]"']{0,199}$ — a scope (namespace) name. */
static bool scope_valid(const char *s)
{
    if (!s || !*s) return false;
    size_t n = strlen(s);
    if (n > MC2DBD_SCOPE_MAX) return false;
    if (isspace((unsigned char)s[0])) return false;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (c == ',' || c == '[' || c == ']' || c == '"' || c == '\'')
            return false;
    }
    return true;
}

/* Append a trimmed, validated, de-duplicated scope to arr. */
static bool scope_add(json_t *arr, const char *raw, char *err_buf, size_t errsz)
{
    char *s = trim_dup(raw);
    if (!s) { set_err(err_buf, errsz, "out of memory"); return false; }
    if (!*s) { free(s); return true; }          /* empty item: skipped */
    if (!scope_valid(s)) {
        char m[300];
        snprintf(m, sizeof m, "X-MaluDB-Scopes: '%.200s' is not a scope name", s);
        set_err(err_buf, errsz, m);
        free(s);
        return false;
    }
    size_t i; json_t *v;
    json_array_foreach(arr, i, v) {
        if (strcmp(json_string_value(v), s) == 0) { free(s); return true; }
    }
    if (json_array_size(arr) >= MC2DBD_MAX_SCOPES) {
        set_err(err_buf, errsz, "X-MaluDB-Scopes lists more than 200 scopes");
        free(s);
        return false;
    }
    json_array_append_new(arr, json_string(s));
    free(s);
    return true;
}

/* X-MaluDB-Scopes → JSON array of strings (NULL = header absent/blank).
 * Accepts a JSON array of strings or a comma-separated list. */
static bool parse_scopes(const char *raw, json_t **out,
                         char *err_buf, size_t errsz)
{
    *out = NULL;
    if (!raw) return true;
    char *text = trim_dup(raw);
    if (!text) { set_err(err_buf, errsz, "out of memory"); return false; }
    if (!*text) { free(text); return true; }

    json_t *arr = json_array();
    bool ok = true;
    if (text[0] == '[') {
        json_error_t je;
        json_t *items = json_loads(text, 0, &je);
        if (!items) {
            set_err(err_buf, errsz, "X-MaluDB-Scopes is not a JSON array");
            ok = false;
        } else if (!json_is_array(items)) {
            set_err(err_buf, errsz, "X-MaluDB-Scopes must be an array of strings");
            ok = false;
        } else {
            size_t i; json_t *v;
            json_array_foreach(items, i, v) {
                if (!json_is_string(v)) {
                    set_err(err_buf, errsz, "X-MaluDB-Scopes must be an array of strings");
                    ok = false;
                    break;
                }
                if (!scope_add(arr, json_string_value(v), err_buf, errsz)) {
                    ok = false;
                    break;
                }
            }
        }
        if (items) json_decref(items);
    } else {
        char *save = NULL;
        /* strtok_r drops empty items, which parse_scopes skips anyway. */
        for (char *tok = strtok_r(text, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
            if (!scope_add(arr, tok, err_buf, errsz)) { ok = false; break; }
        }
    }
    free(text);
    if (!ok) { json_decref(arr); return false; }
    *out = arr;
    return true;
}

/* X-MaluDB-Readonly → bool. Accepts the usual spellings; anything else
 * is malformed (the python API treats unknown values as false; the
 * listener refuses them so a typo cannot silently widen a request). */
static bool parse_readonly(const char *raw, bool *out,
                           char *err_buf, size_t errsz)
{
    *out = false;
    if (!raw) return true;
    char *v = trim_dup(raw);
    if (!v) { set_err(err_buf, errsz, "out of memory"); return false; }
    bool ok = true;
    if (!*v || !strcasecmp(v, "0") || !strcasecmp(v, "false")
        || !strcasecmp(v, "off") || !strcasecmp(v, "no")) {
        *out = false;
    } else if (!strcasecmp(v, "1") || !strcasecmp(v, "true")
               || !strcasecmp(v, "on") || !strcasecmp(v, "yes")) {
        *out = true;
    } else {
        set_err(err_buf, errsz,
                "X-MaluDB-Readonly must be true/false (1/0, on/off, yes/no)");
        ok = false;
    }
    free(v);
    return ok;
}

bool mc2dbd_principal_parse(const mc2dbd_request_ctx *rq,
                            mc2dbd_principal *out,
                            char *err_buf, size_t errsz)
{
    mc2dbd_principal_init(out);
    if (err_buf && errsz) err_buf[0] = 0;

    char *ref = trim_dup(rq->hdr_principal);
    if (rq->hdr_principal && !ref) { set_err(err_buf, errsz, "out of memory"); return false; }
    if (ref && !*ref) { free(ref); ref = NULL; }

    json_t *scopes = NULL;
    bool readonly = false;
    if (!parse_scopes(rq->hdr_scopes, &scopes, err_buf, errsz)) {
        free(ref);
        return false;
    }
    if (!parse_readonly(rq->hdr_readonly, &readonly, err_buf, errsz)) {
        free(ref);
        if (scopes) json_decref(scopes);
        return false;
    }

    if (!ref) {
        if (scopes || readonly) {
            set_err(err_buf, errsz,
                    "X-MaluDB-Scopes / X-MaluDB-Readonly need X-MaluDB-Principal");
            if (scopes) json_decref(scopes);
            return false;
        }
        return true;   /* unbound */
    }
    if (!mc2dbd_principal_ref_valid(ref)) {
        set_err(err_buf, errsz,
                "X-MaluDB-Principal is not a principal reference "
                "(^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,119}$)");
        free(ref);
        if (scopes) json_decref(scopes);
        return false;
    }
    out->ref      = ref;
    out->scopes   = scopes;
    out->readonly = readonly;
    return true;
}

void mc2dbd_principal_to_context(const mc2dbd_principal *p, json_t *ctx)
{
    if (!ctx) return;
    if (p && p->ref) {
        json_object_set_new(ctx, "principal_ref", json_string(p->ref));
        if (p->scopes) json_object_set(ctx, "principal_scopes", p->scopes);
        else           json_object_set_new(ctx, "principal_scopes", json_null());
        json_object_set_new(ctx, "readonly", json_boolean(p->readonly));
    } else {
        json_object_set_new(ctx, "principal_ref", json_null());
        json_object_set_new(ctx, "principal_scopes", json_null());
        json_object_set_new(ctx, "readonly", json_false());
    }
}

char *mc2dbd_principal_scopes_text(const mc2dbd_principal *p)
{
    if (!p || !p->scopes) return NULL;
    return json_dumps(p->scopes, JSON_COMPACT);
}
