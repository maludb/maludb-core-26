# maludb-logsd

V3-LOG-02 log-drain forwarder for MaluDB.

Polls `malu$log_drain` rows, pulls new records from each subscribed
source stream past the per-drain cursor, ships them to the configured
sink (file / http / s3 / otlp_http), records a `malu$log_drain_run`
row, and advances the cursor on success.

## Supported streams

| Stream | Source table | Status |
|---|---|---|
| `audit` | `malu$audit_event` | shipped (Stage E) |
| `realtime_event` | `malu$event` | shipped (Stage E) |
| `queue` | `malu$queue_run` | TODO (followup) |
| `mc2db` | `malu$model_request` / `malu$model_response` | TODO (followup) |

## Supported sinks

| Sink | Mode | Status |
|---|---|---|
| `file` | append JSONL to `destination.path` | shipped |
| `http` | POST JSON batch to `destination.url` | shipped |
| `s3` | upload JSONL batch to `s3://bucket/key_prefix/<ts>.jsonl` | TODO (Stage J follow-up) |
| `otlp_http` | POST OTLP/HTTP logs to `destination.endpoint` | TODO (followup) |

## Environment

| Variable | Purpose |
|---|---|
| `MALUDB_LOGSD_DB` | database name (required) |
| `MALUDB_LOGSD_HOST` / `_PORT` / `_USER` / `_PASSWORD` | libpq overrides |
| `MALUDB_LOGSD_POLL_INTERVAL_MS` | poll cadence (default 5000 ms) |
| `MALUDB_LOGSD_BATCH_SIZE` | per-stream fetch batch (default 100) |
| `MALUDB_LOGSD_LOG_LEVEL` | INFO / DEBUG / WARNING |

## Test surface

`tests/test_smoke.py` exercises:

* file sink end-to-end for `audit`
* http sink end-to-end for `realtime_event`, with a stdlib
  `http.server.BaseHTTPRequestHandler` collecting the POST body
* cursor advance + run-row recording

## Operational notes

* The daemon is intentionally single-process and stateless aside from
  PG-side cursors. Restart-safety comes from `log_drain_advance_cursor`
  only writing after a successful sink delivery.
* When a drain has a `destination_secret_ref`, the secret is resolved
  via `malu$secret`'s inline path. External secret resolvers
  (file:// / https://) come in V3-SECRET-02 (Stage I).

## Where a drain may write

A drain's destination is a row any `maludb_memory_executor` can set, so the
service does not trust it. The operator who runs the service allows
destinations through its environment:

| Setting | Meaning |
|---|---|
| `MALUDB_LOGSD_FILE_ROOT` | The directory the `file` sink may write under. Default `/var/log/maludb/drains` (create it, owned by the service user). A path outside it, through `..` or through a symbolic link is refused; the file itself is never opened through a link. Empty turns the sink off. |
| `MALUDB_LOGSD_HTTP_HOSTS` | Comma-separated hosts (`host` or `host:port`) the `http` sink may POST to. Unset or empty turns the sink off. `*` allows any host. Only `http` and `https`; a host that resolves to a link-local address (the cloud metadata range) is always refused, and redirects are not followed. |

A refused drain records the reason in `malu$log_drain_run` like any other
failed run.
