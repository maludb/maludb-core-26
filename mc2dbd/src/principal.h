/* mc2dbd principal binding — who is asking (maludb_core 0.106.0).
 *
 * The listener holds one tenant login and is the trust boundary the
 * 0.106.0 doctrine asks for: a service that sets the three session
 * settings per request. The caller names the principal with three
 * request headers, the same ones the python API reads:
 *
 *   X-MaluDB-Principal: agent:44
 *   X-MaluDB-Scopes:    ["agent:44","dept:3"]   (JSON array, or a,b,c)
 *   X-MaluDB-Readonly:  true
 *
 * Inside the request transaction the listener then runs
 *   set_config('maludb_core.principal_ref',      ref,    true)
 *   set_config('maludb_core.principal_scopes',   scopes, true)
 *   set_config('maludb_core.principal_readonly', on|off, true)
 * so the engine's row policies, triggers and search paths enforce the
 * principal's grants. The headers can only NARROW what the tenant login
 * may do: an unknown or disabled principal reads nothing, and the scope
 * list is intersected with the stored grants. No X-MaluDB-Principal
 * header = unrestricted, exactly as before 0.106.0 — unless the daemon
 * runs with --require-principal / REQUIRE_PRINCIPAL=1.
 */

#ifndef MC2DBD_PRINCIPAL_H
#define MC2DBD_PRINCIPAL_H

#include "common.h"

/* Raw header values as the HTTP layer saw them (NULL = header absent),
 * plus the one config bit the MCP layer needs to enforce them. */
typedef struct mc2dbd_request_ctx {
    const char *request_user;      /* X-MaluDB-User, "anonymous" if absent */
    const char *hdr_principal;     /* X-MaluDB-Principal */
    const char *hdr_scopes;        /* X-MaluDB-Scopes */
    const char *hdr_readonly;      /* X-MaluDB-Readonly */
    bool        require_principal; /* cfg->require_principal */
} mc2dbd_request_ctx;

/* The parsed, validated principal. ref == NULL means "unbound". */
typedef struct mc2dbd_principal {
    char   *ref;       /* principal_ref, or NULL when unbound */
    json_t *scopes;    /* JSON array of strings, or NULL = no narrowing */
    bool    readonly;
} mc2dbd_principal;

#define MC2DBD_PRINCIPAL_REF_MAX    120   /* ^[A-Za-z0-9][A-Za-z0-9:_.@-]{0,119}$ */
#define MC2DBD_SCOPE_MAX            200   /* ^[^\s,\[\]"'][^,\[\]"']{0,199}$ */
#define MC2DBD_MAX_SCOPES           200

void mc2dbd_principal_init(mc2dbd_principal *p);
void mc2dbd_principal_free(mc2dbd_principal *p);

/* Parse + validate the three headers. Returns true on success (out is
 * populated; out->ref NULL when no X-MaluDB-Principal was sent). Returns
 * false on a malformed header with a user-safe reason in err_buf — the
 * caller answers JSON-RPC -32602 before touching the database. */
bool mc2dbd_principal_parse(const mc2dbd_request_ctx *rq,
                            mc2dbd_principal *out,
                            char *err_buf, size_t errsz);

/* true when the ref passes the engine's principal_ref regex. */
bool mc2dbd_principal_ref_valid(const char *ref);

/* Add principal_ref / principal_scopes / readonly to a tool context
 * object (nulls / false when unbound). */
void mc2dbd_principal_to_context(const mc2dbd_principal *p, json_t *ctx);

/* Compact JSON text of the scope list, or NULL when there is none.
 * Caller frees. */
char *mc2dbd_principal_scopes_text(const mc2dbd_principal *p);

#endif /* MC2DBD_PRINCIPAL_H */
