#!/usr/bin/env bash
# mc2dbd service tests. R1.0-7.
#
# Brings the listener up against the local PG cluster, exercises the
# four critical MCP paths via curl/jq, then tears down. Prerequisites:
#   - maludb_core extension installed (sudo make install in repo root)
#   - psql usable as the local "maludb" user without a password
#   - jq, curl on PATH
#   - mc2dbd binary built (run `make -C mc2dbd` first)

set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${REPO_ROOT}/maludb_mc2dbd"
PSQL="${PSQL:-psql}"
PGUSER="${PGUSER:-maludb}"
PGDATABASE="${PGDATABASE:-maludb}"
PORT="${PORT:-15329}"
HOST="127.0.0.1"
TOKEN="r10-test-token-$$"

PASS=0
FAIL=0
FAILED=()

color() { printf '\033[%sm%s\033[0m\n' "$1" "$2"; }
ok()    { color '32' "PASS  $*"; PASS=$((PASS+1)); }
ko()    { color '31' "FAIL  $*"; FAIL=$((FAIL+1)); FAILED+=("$*"); }

require() {
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "missing: $cmd"; exit 2; }
    done
}
require psql jq curl

[ -x "$BIN" ] || { echo "binary not built: $BIN — run 'make -C mc2dbd'"; exit 2; }

# ---------------------------------------------------------------------
# Seed three exemplar tools (one per impl_type R1.0 cares about) plus a
# stubby SQL function so tools/call has something real to invoke.
# ---------------------------------------------------------------------
SERVER_NAME="r107.test.$$"

cleanup_seed() {
    "$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=0 >/dev/null 2>&1 <<EOF || true
SET search_path TO maludb_core, public;
-- 1. Throwaway server profile ('r107.test.\$\$') and everything under it
-- — plus any 'r107.test.%' sibling a previous run left behind when its
-- seed aborted (a stale one doubles the tools/list expectations).
DELETE FROM malu\$mc2db_invocation
 WHERE tool_id IN (SELECT tool_id FROM malu\$mc2db_tool t
                   JOIN malu\$mc2db_server s USING (server_id)
                   WHERE s.server_name LIKE 'r107.test.%');
DELETE FROM malu\$mc2db_tool t
 USING  malu\$mc2db_server s
 WHERE  t.server_id = s.server_id AND s.server_name LIKE 'r107.test.%';
DELETE FROM malu\$mc2db_server WHERE server_name LIKE 'r107.test.%';
DROP FUNCTION IF EXISTS app_r107_echo(jsonb, jsonb);
DROP SCHEMA   IF EXISTS app_r107 CASCADE;
-- Principal-binding test principal (scope grants cascade).
DELETE FROM malu\$principal
 WHERE owner_schema = 'maludb_core' AND principal_ref = 'agent:r107';
-- 2. R1.1-1 tests 11f/11g register tools under the seeded 'maludb.r10'
-- server profile (not the throwaway one above) for parity with the
-- real-listener tool surface — they need to be deleted by name.
-- Otherwise the field test step-15 tool count sees them as extras.
DELETE FROM malu\$mc2db_invocation
 WHERE tool_id IN (SELECT tool_id FROM malu\$mc2db_tool
                   WHERE tool_name IN
                     ('maludb.r11.echo_external','maludb.r11.slow_external',
                      'maludb.r111.argv_substitute'));
DELETE FROM malu\$mc2db_tool
 WHERE tool_name IN ('maludb.r11.echo_external','maludb.r11.slow_external',
                     'maludb.r111.argv_substitute');
EOF
}

echo "→ seeding test tools under server '${SERVER_NAME}'"
cleanup_seed          # sweep what an aborted earlier run may have left
trap cleanup_seed EXIT   # armed before the seed so a failed seed is swept too
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 <<EOF
SET search_path TO maludb_core, public;

CREATE SCHEMA IF NOT EXISTS app_r107;

CREATE OR REPLACE FUNCTION app_r107.echo(args jsonb, context jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
AS \$body\$
BEGIN
    CALL mc2db.put_object(jsonb_build_object(
        'content', jsonb_build_array(
            jsonb_build_object('type','text',
                'text', 'echo:' || COALESCE(args->>'msg','(none)'))),
        'structuredContent', jsonb_build_object(
            'echoed', COALESCE(args->>'msg',''),
            'call_id', context->>'call_id'),
        'isError', false));
END;
\$body\$;

-- Principal binding (maludb_core 0.106.0): a tool that reports what the
-- engine thinks the session is, beside what the listener put in context.
-- The listener's search_path makes maludb_core the "tenant" schema, so
-- the test principal is registered under owner_schema = maludb_core.
CREATE OR REPLACE FUNCTION app_r107.whoami(args jsonb, context jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
AS \$body\$
BEGIN
    CALL mc2db.put_object(jsonb_build_object(
        'content', jsonb_build_array(
            jsonb_build_object('type','text',
                'text', 'whoami:' || COALESCE(maludb_core.current_principal_ref(), '(unbound)'))),
        'structuredContent', jsonb_build_object(
            'principal_ref',  maludb_core.current_principal_ref(),
            'read_scopes',    to_jsonb(maludb_core.principal_scopes('read')),
            'write_scopes',   to_jsonb(maludb_core.principal_scopes('write')),
            'ctx',            context),
        'isError', false));
END;
\$body\$;

SELECT mc2db.create_server('${SERVER_NAME}', 'R1.0-7 test server') AS server_id;

SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r107.echo',
    description => 'echo args.msg back through put_object',
    implementation_type => 'sql_function',
    impl_metadata => jsonb_build_object('function_signature','app_r107.echo(jsonb, jsonb)'));

SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r107.whoami',
    description => 'report the bound principal and its scopes',
    implementation_type => 'sql_function',
    impl_metadata => jsonb_build_object('function_signature','app_r107.whoami(jsonb, jsonb)'));

-- The tenant facades (maludb_principal_upsert) refuse the maludb_core
-- system schema, so the test rows go in directly (unbound session,
-- so the admin guard trigger lets them through).
DELETE FROM malu\$principal
 WHERE owner_schema = 'maludb_core' AND principal_ref = 'agent:r107';
INSERT INTO malu\$principal (owner_schema, principal_ref, principal_kind, display_name, home_scope)
VALUES ('maludb_core', 'agent:r107', 'agent', 'principal-binding test agent', 'agent:r107');
INSERT INTO malu\$principal_scope (owner_schema, principal_id, scope, access_level)
SELECT 'maludb_core', principal_id, s.scope, s.level
  FROM malu\$principal p,
       (VALUES ('dept:r107','read'), ('team:r107','write')) AS s(scope, level)
 WHERE p.owner_schema = 'maludb_core' AND p.principal_ref = 'agent:r107';

SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r107.exec_demo',
    description => 'external_exec demo — should reject in R1.0',
    implementation_type => 'external_exec',
    impl_metadata => jsonb_build_object('command_path','/usr/local/maludb/tools/demo.py'));

SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r107.proxy_demo',
    description => 'mcp_proxy demo — should reject in R1.0',
    implementation_type => 'mcp_proxy',
    impl_metadata => jsonb_build_object(
        'remote_server_name','docs','remote_tool_name','search',
        'transport_type','http','endpoint_url','http://127.0.0.1:6000'));
EOF

# ---------------------------------------------------------------------
# Start the daemon
# ---------------------------------------------------------------------
LOG="$(mktemp -t mc2dbd-test-XXXXXX.log)"
echo "→ starting maludb_mc2dbd on ${HOST}:${PORT}, log=${LOG}"
"$BIN" --foreground --host "$HOST" --port "$PORT" \
       --pg-conninfo "host=/var/run/postgresql user=${PGUSER} dbname=${PGDATABASE}" \
       --bearer-token "$TOKEN" \
       >"$LOG" 2>&1 &
DAEMON_PID=$!
trap 'kill -TERM "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; cleanup_seed' EXIT

# Wait until the daemon binds the port (max 5s).
for i in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS "http://${HOST}:${PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.5
    if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
        echo "daemon exited before listener was ready; log:"
        cat "$LOG"
        exit 3
    fi
done

# ---------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------
URL="http://${HOST}:${PORT}/"
post() {
    curl -fsS -X POST "$URL" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "X-MaluDB-User: r107-tester" \
        -d "$1"
}

# ---------------------------------------------------------------------
# 1. healthz
# ---------------------------------------------------------------------
if curl -fsS "http://${HOST}:${PORT}/healthz" | grep -q '^ok$'; then
    ok "healthz returns ok"
else
    ko "healthz did not return ok"
fi

# 1b. metrics — Prometheus text format on /metrics (C6, R1.1). The
# endpoint takes the bearer token whenever one is configured.
METRICS="$(curl -fsS -H "Authorization: Bearer ${TOKEN}" "http://${HOST}:${PORT}/metrics" 2>/dev/null || echo "")"
if echo "$METRICS" | grep -q '^maludb_mc2dbd_up 1$' \
   && echo "$METRICS" | grep -q '^# TYPE maludb_mc2dbd_invocations_total counter$' \
   && echo "$METRICS" | grep -q '^# TYPE maludb_model_request_count gauge$'; then
    ok "/metrics exposes maludb_mc2dbd_up + invocations + model_request counters"
else
    ko "/metrics missing expected metric families: $(echo "$METRICS" | head -5 | tr '\n' '|')"
fi

# 1c. /metrics without the token, and with a wrong one, is refused.
CODE_NONE="$(curl -s -o /dev/null -w '%{http_code}' "http://${HOST}:${PORT}/metrics")"
CODE_BAD="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${TOKEN}x" "http://${HOST}:${PORT}/metrics")"
if [ "$CODE_NONE" = "401" ] && [ "$CODE_BAD" = "401" ]; then
    ok "/metrics requires the bearer token"
else
    ko "/metrics without a valid token returned ${CODE_NONE}/${CODE_BAD}, expected 401/401"
fi

# 1d. --host is honoured: the socket is bound to the loopback address
# only, not to every interface.
if command -v ss >/dev/null 2>&1; then
    BOUND="$(ss -Hltn "sport = :${PORT}" | awk '{print $4}' | sort -u | tr '\n' ' ')"
    if [ "$BOUND" = "${HOST}:${PORT} " ]; then
        ok "listener is bound to ${HOST}:${PORT} only"
    else
        ko "listener bound to '${BOUND}', expected '${HOST}:${PORT}'"
    fi
fi

# 1e. A non-loopback bind without a token is refused at start-up.
REFUSE_LOG="$(mktemp -t mc2dbd-refuse-XXXXXX.log)"
REFUSE_RC=0
env -u BEARER_TOKEN -u MALUDB_MC2DBD_TOKEN timeout 10 \
    "$BIN" --foreground --host 0.0.0.0 --port "$((PORT + 1))" \
    --pg-conninfo "host=/var/run/postgresql user=${PGUSER} dbname=${PGDATABASE}" \
    >"$REFUSE_LOG" 2>&1 || REFUSE_RC=$?
if [ "$REFUSE_RC" -eq 4 ] && grep -q 'without a bearer token' "$REFUSE_LOG"; then
    ok "non-loopback bind without a token is refused"
else
    ko "non-loopback bind without a token: exit ${REFUSE_RC}: $(head -3 "$REFUSE_LOG" | tr '\n' '|')"
fi
rm -f "$REFUSE_LOG"

# 1f. An unresolvable --host is an error, not a silent bind to everything.
REFUSE_RC=0
timeout 10 "$BIN" --foreground --host "no-such-host.invalid" --port "$((PORT + 1))" \
    --pg-conninfo "host=/var/run/postgresql user=${PGUSER} dbname=${PGDATABASE}" \
    --bearer-token "$TOKEN" >/dev/null 2>&1 || REFUSE_RC=$?
if [ "$REFUSE_RC" -eq 4 ]; then
    ok "unresolvable bind host is refused"
else
    ko "unresolvable bind host: exit ${REFUSE_RC}, expected 4"
fi

# 2. initialize
RESP="$(post '{"jsonrpc":"2.0","id":1,"method":"initialize"}')" || RESP=""
if echo "$RESP" | jq -e '.result.protocolVersion=="2025-11-25"
                       and .result.serverInfo.name=="maludb_mc2dbd"' >/dev/null; then
    ok "initialize returns serverInfo + protocolVersion"
else
    ko "initialize wrong: $RESP"
fi

# 3. tools/list — all three exemplar tools appear, with _meta.implementation_type
RESP="$(post '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')" || RESP=""
EXPECTED='r107.echo r107.exec_demo r107.proxy_demo r107.whoami'
GOT="$(echo "$RESP" | jq -r '.result.tools[] | .name' | grep '^r107\.' | tr '\n' ' ' | xargs echo)"
if [ "$EXPECTED" = "$GOT" ]; then
    ok "tools/list returns all four exemplar tools (sql_function x2, external_exec, mcp_proxy)"
else
    ko "tools/list wrong; expected '$EXPECTED', got '$GOT'"
fi
if echo "$RESP" | jq -e '
    (.result.tools[] | select(.name=="r107.echo")       | ._meta.implementation_type=="sql_function")
and (.result.tools[] | select(.name=="r107.exec_demo")  | ._meta.implementation_type=="external_exec")
and (.result.tools[] | select(.name=="r107.proxy_demo") | ._meta.implementation_type=="mcp_proxy")' >/dev/null; then
    ok "tools/list _meta.implementation_type correct for each row"
else
    ko "tools/list _meta wrong: $RESP"
fi

# 4. tools/call — sql_function happy path
RESP="$(post '{"jsonrpc":"2.0","id":3,"method":"tools/call",
              "params":{"name":"r107.echo","arguments":{"msg":"hello"}}}')" || RESP=""
if echo "$RESP" | jq -e '
       .result.isError == false
   and (.result.content[0].text | startswith("echo:hello"))
   and .result.structuredContent.echoed == "hello"
   and (.result._meta.call_id | length) == 36' >/dev/null; then
    ok "tools/call sql_function happy path"
else
    ko "sql_function dispatch wrong: $RESP"
fi

# 5. tools/call — external_exec on a missing binary (seed tool points
# at /usr/local/maludb/tools/demo.py which does not exist on a fresh
# install). R1.1-1 wired external_exec, so the dispatcher reports
# the missing binary as an INTERNAL_ERROR rather than the old
# IMPL_TYPE_NOT_AVAILABLE rejection.
RESP="$(post '{"jsonrpc":"2.0","id":4,"method":"tools/call",
              "params":{"name":"r107.exec_demo","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == true
                       and .result._meta.error_code == "INTERNAL_ERROR"
                       and (.result.content[0].text | contains("external_exec command not executable"))' >/dev/null; then
    ok "external_exec seed tool surfaces INTERNAL_ERROR for missing binary (R1.1-1 wired)"
else
    ko "external_exec did not surface INTERNAL_ERROR correctly: $RESP"
fi

# 6. tools/call — mcp_proxy unreachable endpoint should surface as
# UPSTREAM_ERROR now that R1.1-2 has wired the dispatcher. The seed
# tool points at 127.0.0.1:6000 (nothing listening), so the curl
# attempt fails fast with connection refused.
RESP="$(post '{"jsonrpc":"2.0","id":5,"method":"tools/call",
              "params":{"name":"r107.proxy_demo","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == true
                       and .result._meta.error_code == "UPSTREAM_ERROR"' >/dev/null; then
    ok "mcp_proxy unreachable endpoint surfaces UPSTREAM_ERROR (R1.1-2 wired)"
else
    ko "mcp_proxy did not surface UPSTREAM_ERROR: $RESP"
fi

# 7. tools/call — unknown tool → tool error, not protocol error
RESP="$(post '{"jsonrpc":"2.0","id":6,"method":"tools/call",
              "params":{"name":"r107.does_not_exist","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.error == null
                       and .result.isError == true
                       and .result._meta.error_code == "TOOL_NOT_FOUND"' >/dev/null; then
    ok "unknown tool returns tool error (not protocol error)"
else
    ko "unknown tool wrong: $RESP"
fi

# 8. method not found → protocol error
RESP="$(post '{"jsonrpc":"2.0","id":7,"method":"nope/nope"}')" || RESP=""
if echo "$RESP" | jq -e '.error.code == -32601 and .result == null' >/dev/null; then
    ok "unknown method returns JSON-RPC -32601 (protocol error)"
else
    ko "unknown method wrong: $RESP"
fi

# 9. invalid JSON → parse error
RESP="$(curl -fsS -X POST "$URL" -H "Content-Type: application/json" \
            -H "Authorization: Bearer ${TOKEN}" -d 'not json' || true)"
if echo "$RESP" | jq -e '.error.code == -32700' >/dev/null; then
    ok "malformed body returns JSON-RPC -32700 (parse error)"
else
    ko "parse error wrong: $RESP"
fi

# 10. missing bearer token → 401
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$URL" \
              -H "Content-Type: application/json" \
              -d '{"jsonrpc":"2.0","id":99,"method":"initialize"}')"
if [ "$HTTP_CODE" = "401" ]; then
    ok "missing bearer token returns 401"
else
    ko "auth check wrong: HTTP $HTTP_CODE"
fi

# 11. audit row written for every tools/call
ROW_COUNT="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<EOF
SELECT count(*) FROM maludb_core.malu\$mc2db_invocation
WHERE tool_name LIKE 'r107.%' OR tool_name = 'r107.does_not_exist';
EOF
)"
if [ "$ROW_COUNT" -ge 4 ]; then
    ok "audit table has ${ROW_COUNT} R1.0-7 invocation rows"
else
    ko "expected >=4 audit rows, got ${ROW_COUNT}"
fi

# 11b. The seeded R1.0-8 + R1.1-14 maludb.* tools are advertised
RESP="$(post '{"jsonrpc":"2.0","id":50,"method":"tools/list"}')" || RESP=""
for t in maludb.health maludb.catalog.describe maludb.models.list \
         maludb.prompts.list maludb.sessions.create maludb.sessions.get \
         maludb.context.append maludb.context.read maludb.prompts.render \
         maludb.models.submit maludb.responses.get \
         maludb.r10.external_exec_demo maludb.r10.mcp_proxy_demo \
         maludb.memory.search.exact; do
    if echo "$RESP" | jq -e --arg n "$t" '.result.tools[] | select(.name==$n)' >/dev/null; then :;
    else ko "tools/list missing seeded tool: $t"; continue; fi
done
ok "tools/list advertises all 14 R1.0-8 + R1.1-14 seeded tools"

# 11c. maludb.health through the listener
RESP="$(post '{"jsonrpc":"2.0","id":51,"method":"tools/call",
              "params":{"name":"maludb.health","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.status == "ok"
                       and (.result.structuredContent.version | length) > 0' >/dev/null; then
    ok "maludb.health through listener returns status=ok + version"
else
    ko "maludb.health wrong: $RESP"
fi

# 11d. maludb.catalog.describe through the listener
RESP="$(post '{"jsonrpc":"2.0","id":52,"method":"tools/call",
              "params":{"name":"maludb.catalog.describe","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.schema == "maludb_core"
                       and (.result.structuredContent.tables | length) > 10' >/dev/null; then
    ok "maludb.catalog.describe through listener returns >10 maludb_core tables"
else
    ko "maludb.catalog.describe wrong: $RESP"
fi

# 11d.5 maludb.memory.search.exact through the listener — registers a
# small compartment + chunk inline, queries via the tool, expects a
# ranked result. Vectors are 4-dim normalized so the math is legible.
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<'PSQL'
SET search_path TO maludb_core, public;
SELECT register_vector_compartment(
    'r114-svc-test', 'svc-subj', 'svc-verb', 4, 'svc-test-4d', 'cosine')
   AS svc_cid \gset
SELECT register_vector_chunk(:svc_cid, 'aligned-x',
    vector_from_real_array('{0.95,0.10,0.05,0.05}'::real[]));
SELECT register_vector_chunk(:svc_cid, 'aligned-y',
    vector_from_real_array('{0.05,0.95,0.10,0.05}'::real[]));
PSQL
QB64=$(printf '\x66\xf0\xa9\x3f\xcd\xcc\xcc\x3d\xcd\xcc\x4c\x3d\xcd\xcc\x4c\x3d' | base64 -w0)
# The bytes above pack {0.85, 0.10, 0.05, 0.05} as little-endian float32.
# A real client would build this from its embedding model output.
RESP="$(post "$(jq -nc --arg q "$QB64" '{
    jsonrpc:"2.0",id:54,method:"tools/call",
    params:{name:"maludb.memory.search.exact",
            arguments:{namespace:"r114-svc-test",
                       subject:"svc-subj",verb:"svc-verb",
                       query_embedding_b64:$q,limit:2,metric:"cosine"}}}')")"
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.results[0].source_text == "aligned-x"
                       and (.result.structuredContent.results | length) == 2' >/dev/null; then
    ok "maludb.memory.search.exact ranks aligned-x first via listener"
else
    ko "maludb.memory.search.exact wrong: $RESP"
fi

# 11e. R1.1-1 — the seeded external_exec_demo exemplar's command_path
# does not exist on a fresh box. With external_exec now wired (R1.1-1),
# the listener no longer rejects with IMPL_TYPE_NOT_AVAILABLE; it
# attempts the spawn, fails the access(X_OK) pre-check, and returns
# INTERNAL_ERROR with a "not executable" message. mcp_proxy is still
# deferred and still returns IMPL_TYPE_NOT_AVAILABLE.
RESP="$(post '{"jsonrpc":"2.0","id":53,"method":"tools/call",
              "params":{"name":"maludb.r10.external_exec_demo","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == true
                       and (.result._meta.error_code == "INTERNAL_ERROR"
                         or .result._meta.error_code == "IMPL_TYPE_NOT_AVAILABLE")' >/dev/null; then
    ok "external_exec exemplar with missing binary fails closed"
else
    ko "external_exec exemplar wrong: $RESP"
fi

RESP="$(post '{"jsonrpc":"2.0","id":53,"method":"tools/call",
              "params":{"name":"maludb.r10.mcp_proxy_demo","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == true
                       and .result._meta.error_code == "UPSTREAM_ERROR"' >/dev/null; then
    ok "seeded mcp_proxy exemplar surfaces UPSTREAM_ERROR (R1.1-2 wired, unreachable seed endpoint)"
else
    ko "seeded mcp_proxy exemplar wrong: $RESP"
fi

# 11f. R1.1-1 happy path — register an external_exec tool inline that
# points at our echo_tool.sh fixture, call it, and verify the
# structuredContent round-trip.
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
ECHO_TOOL="$TESTS_DIR/exec-tools/echo_tool.sh"
chmod +x "$ECHO_TOOL"
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<PSQL
SET search_path TO maludb_core, public;
DELETE FROM malu\$mc2db_tool WHERE tool_name IN
    ('maludb.r11.echo_external','maludb.r11.slow_external');
SELECT mc2db.register_tool(
    server_name => 'maludb.r10',
    tool_name   => 'maludb.r11.echo_external',
    description => 'R1.1-1 service test — echo via external_exec.',
    implementation_type => 'external_exec',
    input_schema  => '{"type":"object"}'::jsonb,
    output_schema => '{"type":"object"}'::jsonb,
    impl_metadata => jsonb_build_object(
        'command_path',  '$ECHO_TOOL',
        'argv_template', '[]'::jsonb,
        'environment',   '{}'::jsonb));
PSQL
RESP="$(post "$(jq -nc '{
    jsonrpc:"2.0",id:55,method:"tools/call",
    params:{name:"maludb.r11.echo_external",
            arguments:{ping:"r11"}}}')")"
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.marker == "external_exec_ok"
                       and .result.structuredContent.arguments.ping == "r11"' >/dev/null; then
    ok "external_exec round-trips arguments via stdin/stdout"
else
    ko "external_exec round-trip wrong: $RESP"
fi

# 11g. R1.1-1 — timeout enforcement. Register a tool that sleeps longer
# than its timeout_ms; expect TOOL_EXECUTION_ERROR with "timed out".
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<PSQL
SET search_path TO maludb_core, public;
SELECT mc2db.register_tool(
    server_name => 'maludb.r10',
    tool_name   => 'maludb.r11.slow_external',
    description => 'R1.1-1 service test — timeout enforcement.',
    implementation_type => 'external_exec',
    input_schema  => '{"type":"object"}'::jsonb,
    output_schema => '{"type":"object"}'::jsonb,
    impl_metadata => jsonb_build_object(
        'command_path',  '/bin/sleep',
        'argv_template', '["3"]'::jsonb,
        'environment',   '{}'::jsonb));
UPDATE malu\$mc2db_tool SET timeout_ms = 500
 WHERE tool_name = 'maludb.r11.slow_external';
PSQL
RESP="$(post '{"jsonrpc":"2.0","id":56,"method":"tools/call",
              "params":{"name":"maludb.r11.slow_external","arguments":{}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == true
                       and (.result.content[0].text | test("timed out"))' >/dev/null; then
    ok "external_exec enforces timeout_ms"
else
    ko "external_exec timeout wrong: $RESP"
fi

# 11h. R1.1-2 — mcp_proxy http round-trip via a stub MCP server.
EXEC_TOOLS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/exec-tools" && pwd)"
HTTP_PORT=$((50000 + RANDOM % 10000))
"$EXEC_TOOLS_DIR/proxy_http_stub.py" "$HTTP_PORT" >/dev/null 2>&1 &
HTTP_STUB_PID=$!
trap 'kill -TERM "$HTTP_STUB_PID" 2>/dev/null || true; kill -TERM "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; cleanup_seed' EXIT

# Wait for stub to bind.
for _ in 1 2 3 4 5 6 7 8; do
    if curl -fsS -X POST "http://127.0.0.1:${HTTP_PORT}/" \
            -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","id":"ping","method":"x"}' \
            >/dev/null 2>&1; then break; fi
    sleep 0.2
done

"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<EOF
SET search_path TO maludb_core, mc2db, public;
SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r112.proxy_http_echo',
    description => 'R1.1-2 service test — mcp_proxy/http round-trip.',
    implementation_type => 'mcp_proxy',
    impl_metadata => jsonb_build_object(
        'remote_server_name','test_stub',
        'remote_tool_name','echo',
        'transport_type','http',
        'endpoint_url','http://127.0.0.1:${HTTP_PORT}/'));
EOF

RESP="$(post '{"jsonrpc":"2.0","id":17,"method":"tools/call",
              "params":{"name":"r112.proxy_http_echo",
                        "arguments":{"hello":"world"}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and (.result.content[0].text | startswith("http_echo:"))
                       and .result.structuredContent.params.arguments.hello == "world"' >/dev/null; then
    ok "mcp_proxy/http: round-trip echoes through stub server"
else
    ko "mcp_proxy/http round-trip failed: $RESP"
fi

kill -TERM "$HTTP_STUB_PID" 2>/dev/null || true
wait "$HTTP_STUB_PID" 2>/dev/null || true

# 11i. R1.1-2 — mcp_proxy stdio round-trip.
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<EOF
SET search_path TO maludb_core, mc2db, public;
SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r112.proxy_stdio_echo',
    description => 'R1.1-2 service test — mcp_proxy/stdio round-trip.',
    implementation_type => 'mcp_proxy',
    impl_metadata => jsonb_build_object(
        'remote_server_name','test_stub',
        'remote_tool_name','echo',
        'transport_type','stdio',
        'command_path','${EXEC_TOOLS_DIR}/proxy_stdio_stub.py',
        'argv','[]'::jsonb));
EOF

RESP="$(post '{"jsonrpc":"2.0","id":18,"method":"tools/call",
              "params":{"name":"r112.proxy_stdio_echo",
                        "arguments":{"foo":"bar"}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and (.result.content[0].text | startswith("stdio_echo:"))
                       and .result.structuredContent.params.arguments.foo == "bar"' >/dev/null; then
    ok "mcp_proxy/stdio: round-trip echoes through forked child"
else
    ko "mcp_proxy/stdio round-trip failed: $RESP"
fi

# 11j. R1.1-3 — http_endpoint round-trip via the existing
# proxy_http_stub.py (it returns a valid JSON object, which is all
# http_endpoint cares about).
HTTP_EP_PORT=$((50000 + RANDOM % 10000))
"$EXEC_TOOLS_DIR/proxy_http_stub.py" "$HTTP_EP_PORT" >/dev/null 2>&1 &
HTTP_EP_STUB_PID=$!
trap 'kill -TERM "$HTTP_EP_STUB_PID" 2>/dev/null || true; kill -TERM "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; cleanup_seed' EXIT

for _ in 1 2 3 4 5 6 7 8; do
    if curl -fsS -X POST "http://127.0.0.1:${HTTP_EP_PORT}/" \
            -H 'Content-Type: application/json' -d '{}' >/dev/null 2>&1; then break; fi
    sleep 0.2
done

"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<EOF
SET search_path TO maludb_core, mc2db, public;
SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r113.http_endpoint_echo',
    description => 'R1.1-3 service test — http_endpoint POST round-trip.',
    implementation_type => 'http_endpoint',
    impl_metadata => jsonb_build_object(
        'endpoint_url','http://127.0.0.1:${HTTP_EP_PORT}/',
        'http_method','POST',
        'static_headers', jsonb_build_object('X-Test','c3'),
        'auth_type','bearer',
        'auth_token','demo-token'));
EOF

RESP="$(post '{"jsonrpc":"2.0","id":19,"method":"tools/call",
              "params":{"name":"r113.http_endpoint_echo",
                        "arguments":{"hi":"there"}}}')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and (.result.structuredContent.result.content[0].text | startswith("http_echo:"))' >/dev/null; then
    ok "http_endpoint: POST round-trip, JSON response routed to structuredContent"
else
    ko "http_endpoint round-trip failed: $RESP"
fi

# 11j2. The output limit stops the transfer; the oversized body is an
# upstream error, not a buffered response.
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<EOF
UPDATE maludb_core.malu\$mc2db_tool SET max_output_bytes = 16
 WHERE tool_name = 'r113.http_endpoint_echo';
EOF
RESP="$(post '{"jsonrpc":"2.0","id":191,"method":"tools/call",
              "params":{"name":"r113.http_endpoint_echo",
                        "arguments":{"hi":"there"}}}')" || RESP=""
LIMIT_ROWS="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A -c "
SELECT count(*) FROM maludb_core.\"malu\$mc2db_invocation\"
WHERE tool_name = 'r113.http_endpoint_echo'
  AND error_message LIKE '%exceeds max_output_bytes=16%'")"
if echo "$RESP" | jq -e '.result.isError == true
                       and .result._meta.error_code == "UPSTREAM_ERROR"' >/dev/null \
   && [ "$LIMIT_ROWS" -ge 1 ]; then
    ok "http_endpoint: response over max_output_bytes is cut off and reported"
else
    ko "http_endpoint size limit wrong: $RESP"
fi

# 11j3. Only http and https are fetched: a file:// URL in a tool row
# must not read a local file.
FILE_URL_OK=1
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null 2>&1 <<EOF || FILE_URL_OK=0
SET search_path TO maludb_core, mc2db, public;
SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r113.http_endpoint_file',
    description => 'service test — file:// must be refused.',
    implementation_type => 'http_endpoint',
    impl_metadata => jsonb_build_object(
        'endpoint_url','file:///etc/hostname',
        'http_method','GET'));
EOF
if [ "$FILE_URL_OK" -eq 0 ]; then
    ok "http_endpoint: file:// URL rejected at register time"
else
    RESP="$(post '{"jsonrpc":"2.0","id":192,"method":"tools/call",
                  "params":{"name":"r113.http_endpoint_file","arguments":{}}}')" || RESP=""
    if echo "$RESP" | jq -e '.result.isError == true' >/dev/null \
       && ! echo "$RESP" | grep -q "$(cat /etc/hostname)"; then
        ok "http_endpoint: file:// URL is refused by the listener"
    else
        ko "http_endpoint fetched a file:// URL: $RESP"
    fi
fi

# 11k. http_endpoint missing endpoint_url is rejected at register time
# (not at dispatch). Verify register_tool raises.
REG_FAIL="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A -v ON_ERROR_STOP=0 <<EOF 2>&1 || true
SET search_path TO maludb_core, mc2db, public;
SELECT mc2db.register_tool(
    server_name => '${SERVER_NAME}',
    tool_name   => 'r113.http_endpoint_bad',
    description => 'should fail — no endpoint_url',
    implementation_type => 'http_endpoint',
    impl_metadata => '{}'::jsonb);
EOF
)"
if echo "$REG_FAIL" | grep -q 'MC2DB_IMPL_METADATA_MISSING'; then
    ok "register_tool rejects http_endpoint without endpoint_url"
else
    ko "register_tool did not reject missing endpoint_url: $REG_FAIL"
fi

kill -TERM "$HTTP_EP_STUB_PID" 2>/dev/null || true
wait "$HTTP_EP_STUB_PID" 2>/dev/null || true

# 11l. R1.1-1.1 — argv_template {{key}} substitution. Register a tool
# whose argv_template references arguments via {{name}} and {{age}}.
# The fixture echoes its argv back; verify substitution happened.
ARGV_TOOL="$TESTS_DIR/exec-tools/argv_dump_tool.sh"
chmod +x "$ARGV_TOOL"
"$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -v ON_ERROR_STOP=1 >/dev/null <<PSQL
SET search_path TO maludb_core, public;
DELETE FROM malu\$mc2db_tool WHERE tool_name = 'maludb.r111.argv_substitute';
SELECT mc2db.register_tool(
    server_name => 'maludb.r10',
    tool_name   => 'maludb.r111.argv_substitute',
    description => 'R1.1-1.1 service test — argv_template {{key}} substitution.',
    implementation_type => 'external_exec',
    input_schema  => '{"type":"object"}'::jsonb,
    output_schema => '{"type":"object"}'::jsonb,
    impl_metadata => jsonb_build_object(
        'command_path',  '$ARGV_TOOL',
        'argv_template', '["--name={{name}}","--age={{age}}","--mode={{mode}}","--unmatched={{missing}}"]'::jsonb,
        'environment',   '{}'::jsonb));
PSQL
RESP="$(post "$(jq -nc '{
    jsonrpc:"2.0",id:60,method:"tools/call",
    params:{name:"maludb.r111.argv_substitute",
            arguments:{name:"Alice", age:42, mode:"production"}}}')")"
if echo "$RESP" | jq -e '
    .result.isError == false
    and .result.structuredContent.marker == "argv_substitute_ok"
    and (.result.structuredContent.argv | index("--name=Alice"))     != null
    and (.result.structuredContent.argv | index("--age=42"))         != null
    and (.result.structuredContent.argv | index("--mode=production")) != null
    and (.result.structuredContent.argv | index("--unmatched={{missing}}")) != null
' >/dev/null; then
    ok "argv_template: {{key}} substituted from arguments; unmatched left as-is"
else
    ko "argv_template substitution wrong: $RESP"
fi

# 11m. A value that contains a placeholder is copied literally: its own
# placeholder must not loop (the listener used to spin until it ran out
# of memory), and another key's placeholder must not be expanded into a
# slot the template never gave that key.
RESP="$(curl -fsS --max-time 15 -X POST "$URL" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${TOKEN}" \
    -d "$(jq -nc '{
    jsonrpc:"2.0",id:61,method:"tools/call",
    params:{name:"maludb.r111.argv_substitute",
            arguments:{name:"x {{name}} y", age:"{{mode}}", mode:"secret"}}}')" || echo "")"
if echo "$RESP" | jq -e '
    .result.isError == false
    and (.result.structuredContent.argv | index("--name=x {{name}} y")) != null
    and (.result.structuredContent.argv | index("--age={{mode}}"))      != null
    and (.result.structuredContent.argv | index("--mode=secret"))       != null
' >/dev/null; then
    ok "argv_template: placeholders inside argument values are not expanded"
else
    ko "argv_template self/second-order placeholder wrong: $RESP"
fi
if curl -fsS --max-time 5 "http://${HOST}:${PORT}/healthz" | grep -q '^ok$'; then
    ok "listener still answers after the self-referencing argument"
else
    ko "listener stopped answering after the self-referencing argument"
fi

# 12. audit row: after R1.1-2 the mcp_proxy seed tool surfaces
# UPSTREAM_ERROR (not IMPL_TYPE_NOT_AVAILABLE — that branch is gone
# entirely once R1.1-3 lands; all four impl_types are wired). Verify
# the audit captures the mcp_proxy outcome correctly.
UPSTREAM_ROWS="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<EOF
SELECT count(*) FROM maludb_core.malu\$mc2db_invocation
WHERE error_code = 'UPSTREAM_ERROR'
  AND implementation_type = 'mcp_proxy';
EOF
)"
if [ "$UPSTREAM_ROWS" -ge 1 ]; then
    ok "audit captures mcp_proxy UPSTREAM_ERROR for unreachable endpoint"
else
    ko "expected mcp_proxy UPSTREAM_ERROR audit row, found ${UPSTREAM_ROWS}"
fi

# 12b. audit row for the external_exec round-trip — verify success was
# recorded with implementation_type='external_exec'.
EXEC_OK="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<EOF
SELECT count(*) FROM maludb_core.malu\$mc2db_invocation
WHERE tool_name = 'maludb.r11.echo_external'
  AND implementation_type = 'external_exec'
  AND success IS TRUE;
EOF
)"
if [ "$EXEC_OK" -ge 1 ]; then
    ok "audit captures external_exec success row"
else
    ko "audit missing external_exec success row: ${EXEC_OK}"
fi

# ---------------------------------------------------------------------
# 13. Principal binding (maludb_core 0.106.0). The listener reads
# X-MaluDB-Principal / X-MaluDB-Scopes / X-MaluDB-Readonly, validates
# them before any SQL, and SET LOCALs the three engine settings inside
# the request transaction. r107.whoami reports what the engine sees
# (current_principal_ref / principal_scopes) beside the tool context.
# ---------------------------------------------------------------------
# post_p: like post, plus whatever extra -H arguments follow the body.
post_p() {
    local body="$1"; shift
    curl -fsS -X POST "$URL" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "X-MaluDB-User: r107-tester" \
        "$@" \
        -d "$body"
}
WHOAMI='{"jsonrpc":"2.0","id":70,"method":"tools/call","params":{"name":"r107.whoami","arguments":{}}}'
AUDIT_SQL="SELECT count(*) FROM maludb_core.malu\$mc2db_invocation WHERE tool_name = 'r107.whoami';"
audit_count() { "$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A -c "$AUDIT_SQL"; }

# 13a. no principal header → unbound, exactly as before 0.106.0
RESP="$(post_p "$WHOAMI")" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.principal_ref == null
                       and .result.structuredContent.read_scopes == null
                       and .result.structuredContent.ctx.principal_ref == null
                       and .result.structuredContent.ctx.principal_scopes == null
                       and .result.structuredContent.ctx.readonly == false
                       and .result.structuredContent.ctx.request_user == "r107-tester"' >/dev/null; then
    ok "principal: no header → unbound session, context carries nulls + readonly=false"
else
    ko "principal: unbound call wrong: $RESP"
fi

# 13b. X-MaluDB-Principal alone → engine sees the principal + its grants
RESP="$(post_p "$WHOAMI" -H 'X-MaluDB-Principal: agent:r107')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.principal_ref == "agent:r107"
                       and (.result.structuredContent.read_scopes  | sort) == ["agent:r107","dept:r107","team:r107"]
                       and (.result.structuredContent.write_scopes | sort) == ["agent:r107","team:r107"]
                       and .result.structuredContent.ctx.principal_ref == "agent:r107"
                       and .result.structuredContent.ctx.principal_scopes == null
                       and .result.structuredContent.ctx.readonly == false
                       and (.result.content[0].text == "whoami:agent:r107")' >/dev/null; then
    ok "principal: X-MaluDB-Principal binds the session (current_principal_ref + principal_scopes)"
else
    ko "principal: bound call wrong: $RESP"
fi

# 13c. X-MaluDB-Scopes (JSON array) narrows, never widens
RESP="$(post_p "$WHOAMI" -H 'X-MaluDB-Principal: agent:r107' \
                         -H 'X-MaluDB-Scopes: ["dept:r107","other:zzz"]')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.read_scopes == ["dept:r107"]
                       and .result.structuredContent.write_scopes == []
                       and .result.structuredContent.ctx.principal_scopes == ["dept:r107","other:zzz"]' >/dev/null; then
    ok "principal: X-MaluDB-Scopes JSON array narrows the grants (ungranted scope ignored)"
else
    ko "principal: scope narrowing wrong: $RESP"
fi

# 13d. X-MaluDB-Scopes as a comma-separated list (python API parity)
RESP="$(post_p "$WHOAMI" -H 'X-MaluDB-Principal: agent:r107' \
                         -H 'X-MaluDB-Scopes: team:r107, agent:r107')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and (.result.structuredContent.read_scopes | sort) == ["agent:r107","team:r107"]
                       and .result.structuredContent.ctx.principal_scopes == ["team:r107","agent:r107"]' >/dev/null; then
    ok "principal: X-MaluDB-Scopes comma list accepted"
else
    ko "principal: comma scopes wrong: $RESP"
fi

# 13e. X-MaluDB-Readonly refuses every scoped write (write scopes empty)
RESP="$(post_p "$WHOAMI" -H 'X-MaluDB-Principal: agent:r107' \
                         -H 'X-MaluDB-Readonly: true')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and (.result.structuredContent.read_scopes | length) == 3
                       and .result.structuredContent.write_scopes == []
                       and .result.structuredContent.ctx.readonly == true' >/dev/null; then
    ok "principal: X-MaluDB-Readonly → principal_scopes(write) is empty, context.readonly=true"
else
    ko "principal: readonly wrong: $RESP"
fi

# 13f. unknown principal: not the listener's problem — the engine
# answers with an empty scope set (nothing readable), no refusal.
RESP="$(post_p "$WHOAMI" -H 'X-MaluDB-Principal: agent:nobody-r107')" || RESP=""
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.principal_ref == "agent:nobody-r107"
                       and .result.structuredContent.read_scopes == []' >/dev/null; then
    ok "principal: unknown principal is served with an empty scope set (engine decides)"
else
    ko "principal: unknown principal wrong: $RESP"
fi

# 13g. malformed headers → JSON-RPC -32602 before any SQL (no audit row)
BEFORE="$(audit_count)"
bad=0
check_invalid() {   # $1 = label, rest = curl -H args
    local label="$1"; shift
    local r
    r="$(post_p "$WHOAMI" "$@" || true)"
    if echo "$r" | jq -e '.error.code == -32602 and .result == null' >/dev/null; then :;
    else ko "principal: $label not refused with -32602: $r"; bad=1; fi
}
check_invalid "ref with leading colon"       -H 'X-MaluDB-Principal: :bad'
check_invalid "ref with space"               -H 'X-MaluDB-Principal: agent 44'
check_invalid "ref too long"                 -H "X-MaluDB-Principal: a$(printf 'x%.0s' $(seq 1 120))"
check_invalid "scopes not JSON"              -H 'X-MaluDB-Principal: agent:r107' -H 'X-MaluDB-Scopes: [not json'
check_invalid "scopes array of non-strings"  -H 'X-MaluDB-Principal: agent:r107' -H 'X-MaluDB-Scopes: [1,2]'
check_invalid "scopes JSON object"           -H 'X-MaluDB-Principal: agent:r107' -H 'X-MaluDB-Scopes: {"a":1}'
check_invalid "scope with quote"             -H 'X-MaluDB-Principal: agent:r107' -H "X-MaluDB-Scopes: dept:1,o'clock"
check_invalid "readonly garbage"             -H 'X-MaluDB-Principal: agent:r107' -H 'X-MaluDB-Readonly: maybe'
check_invalid "scopes without principal"     -H 'X-MaluDB-Scopes: ["dept:r107"]'
check_invalid "readonly without principal"   -H 'X-MaluDB-Readonly: true'
AFTER="$(audit_count)"
if [ "$bad" -eq 0 ] && [ "$BEFORE" = "$AFTER" ]; then
    ok "principal: 10 malformed header shapes refused with -32602, no audit row written"
elif [ "$bad" -eq 0 ]; then
    ko "principal: malformed headers refused but audit rows grew ${BEFORE} → ${AFTER}"
fi

# 13h. tools/list honours the same headers (bound list works; malformed refused)
RESP="$(post_p '{"jsonrpc":"2.0","id":71,"method":"tools/list"}' \
               -H 'X-MaluDB-Principal: agent:r107' -H 'X-MaluDB-Readonly: 1')" || RESP=""
if echo "$RESP" | jq -e '.result.tools[] | select(.name=="r107.whoami")' >/dev/null; then
    ok "principal: tools/list with principal headers lists tools"
else
    ko "principal: bound tools/list wrong: $RESP"
fi
RESP="$(post_p '{"jsonrpc":"2.0","id":72,"method":"tools/list"}' \
               -H 'X-MaluDB-Principal: not valid' || true)"
if echo "$RESP" | jq -e '.error.code == -32602' >/dev/null; then
    ok "principal: tools/list with a malformed principal refused with -32602"
else
    ko "principal: malformed tools/list wrong: $RESP"
fi

# 13i. audit row carries the principal when the extension has the
# columns (not in 0.106.0 — the listener writes them as soon as they
# exist; until then request_user is still recorded).
HAS_COLS="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<'EOF'
SELECT count(*) FROM pg_attribute
 WHERE attrelid = 'maludb_core.malu$mc2db_invocation'::regclass
   AND attname IN ('principal_ref','principal_scopes','principal_readonly')
   AND NOT attisdropped;
EOF
)"
if [ "$HAS_COLS" = "3" ]; then
    PR_ROWS="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<'EOF'
SELECT count(*) FROM maludb_core.malu$mc2db_invocation
 WHERE tool_name = 'r107.whoami' AND principal_ref = 'agent:r107'
   AND request_user = 'r107-tester'
   AND principal_scopes @> '["dept:r107"]'::jsonb;
EOF
)"
    if [ "$PR_ROWS" -ge 1 ]; then
        ok "principal: audit rows carry principal_ref + principal_scopes beside request_user"
    else
        ko "principal: audit rows missing principal columns content: ${PR_ROWS}"
    fi
else
    WHO_ROWS="$("$PSQL" -U "$PGUSER" -d "$PGDATABASE" -X -q -t -A <<'EOF'
SELECT count(*) FROM maludb_core.malu$mc2db_invocation
 WHERE tool_name = 'r107.whoami' AND request_user = 'r107-tester' AND success;
EOF
)"
    if [ "$WHO_ROWS" -ge 5 ]; then
        ok "principal: audit rows written (extension has no principal columns yet — principal not recorded; SKIP column check)"
    else
        ko "principal: expected >=5 r107.whoami audit rows, got ${WHO_ROWS}"
    fi
fi

# 13j. REQUIRE_PRINCIPAL=1: a second daemon that refuses bare calls.
PORT2=$((PORT + 1))
LOG2="$(mktemp -t mc2dbd-test-rp-XXXXXX.log)"
REQUIRE_PRINCIPAL=1 "$BIN" --foreground --host "$HOST" --port "$PORT2" \
       --pg-conninfo "host=/var/run/postgresql user=${PGUSER} dbname=${PGDATABASE}" \
       --bearer-token "$TOKEN" \
       >"$LOG2" 2>&1 &
DAEMON2_PID=$!
trap 'kill -TERM "$DAEMON2_PID" 2>/dev/null || true; kill -TERM "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; cleanup_seed' EXIT
for i in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS "http://${HOST}:${PORT2}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.5
done
URL2="http://${HOST}:${PORT2}/"
post2() {
    local body="$1"; shift
    curl -fsS -X POST "$URL2" -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" "$@" -d "$body"
}
RESP="$(post2 "$WHOAMI" || true)"
if echo "$RESP" | jq -e '.error.code == -32001 and (.error.message | test("principal required"))' >/dev/null; then
    ok "require-principal: bare tools/call refused with -32001 principal required"
else
    ko "require-principal: bare tools/call wrong: $RESP"
fi
RESP="$(post2 '{"jsonrpc":"2.0","id":73,"method":"tools/list"}' || true)"
if echo "$RESP" | jq -e '.error.code == -32001' >/dev/null; then
    ok "require-principal: bare tools/list refused with -32001"
else
    ko "require-principal: bare tools/list wrong: $RESP"
fi
RESP="$(post2 '{"jsonrpc":"2.0","id":74,"method":"initialize"}' || true)"
if echo "$RESP" | jq -e '.result.serverInfo.name == "maludb_mc2dbd"' >/dev/null; then
    ok "require-principal: initialize still answers (handshake needs no principal)"
else
    ko "require-principal: initialize wrong: $RESP"
fi
RESP="$(post2 "$WHOAMI" -H 'X-MaluDB-Principal: agent:r107' || true)"
if echo "$RESP" | jq -e '.result.isError == false
                       and .result.structuredContent.principal_ref == "agent:r107"' >/dev/null; then
    ok "require-principal: call with X-MaluDB-Principal served"
else
    ko "require-principal: bound call wrong: $RESP"
fi
if grep -q 'principal binding: required' "$LOG2"; then
    ok "require-principal: daemon logs the policy at startup"
else
    ko "require-principal: startup log missing policy line: $(head -3 "$LOG2" | tr '\n' '|')"
fi
kill -TERM "$DAEMON2_PID" 2>/dev/null || true
wait "$DAEMON2_PID" 2>/dev/null || true
rm -f "$LOG2"

echo
if [ "$FAIL" -eq 0 ]; then
    color '32' "All ${PASS} mc2dbd service tests passed."
    rm -f "$LOG"
    exit 0
else
    color '31' "${FAIL} of $((PASS+FAIL)) tests failed:"
    for m in "${FAILED[@]}"; do echo "    - $m"; done
    echo "daemon log: $LOG"
    exit 1
fi
