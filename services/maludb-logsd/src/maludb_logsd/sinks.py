"""Sinks. Each ship() raises on failure; the worker catches and records.

A sink is constructed with the drain's destination jsonb dict and the
optional inline secret value (for the http / s3 / otlp_http kinds that
need credentials). The worker decides when to call ship().

Destinations are data: any role that may call log_drain_set writes them.
The operator of the service, not that role, decides where the service may
write, through two environment settings:

  MALUDB_LOGSD_FILE_ROOT   directory the file sink may write under
                           (default /var/log/maludb/drains). A path outside
                           it, through "..", or through a symbolic link, is
                           refused. Empty = the file sink is off.
  MALUDB_LOGSD_HTTP_HOSTS  comma-separated host names (or host:port) the
                           http sink may POST to. Unset or empty = the http
                           sink is off. "*" allows any host; even then only
                           http and https, and never a link-local address
                           (the cloud metadata range).
"""

from __future__ import annotations

import ipaddress
import json
import os
import socket
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

DEFAULT_FILE_ROOT = "/var/log/maludb/drains"


class SinkError(RuntimeError):
    pass


def make_sink(kind: str, destination: dict[str, Any], secret_value: str | None):
    if kind == "file":
        return FileSink(destination)
    if kind == "http":
        return HttpSink(destination, secret_value)
    if kind in ("s3", "otlp_http"):
        raise SinkError(f"sink kind '{kind}' is not yet implemented "
                        f"(maludb-logsd v0.1.0 ships file + http only)")
    raise SinkError(f"unknown sink kind: {kind}")


class FileSink:
    """Append-only JSON Lines to destination['path']."""

    def __init__(self, destination: dict[str, Any]) -> None:
        path = destination.get("path")
        if not path:
            raise SinkError("file sink requires destination.path")
        root = os.environ.get("MALUDB_LOGSD_FILE_ROOT", DEFAULT_FILE_ROOT)
        if not root:
            raise SinkError("file sink is disabled (MALUDB_LOGSD_FILE_ROOT is empty)")
        root = os.path.realpath(root)
        # The directory is resolved (symbolic links and ".." included) and must
        # be the root or below it; the file itself is opened without following
        # a link, so a link planted in the root cannot redirect the write.
        parent = os.path.realpath(os.path.dirname(os.path.abspath(str(path))))
        name = os.path.basename(str(path))
        if not name or name in (".", ".."):
            raise SinkError("file sink: destination.path names no file")
        if parent != root and not parent.startswith(root + os.sep):
            raise SinkError(f"file sink: destination.path is outside the allowed "
                            f"directory {root} (MALUDB_LOGSD_FILE_ROOT)")
        # Parent dir must exist; we do not create it.
        if not os.path.isdir(parent):
            raise SinkError(f"file sink: parent directory does not exist: {parent}")
        self._path = os.path.join(parent, name)

    def ship(self, batch: list[dict[str, Any]]) -> tuple[int, int]:
        body = "\n".join(json.dumps(r, default=str) for r in batch) + "\n"
        try:
            fd = os.open(self._path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o640)
        except OSError as e:
            raise SinkError(f"file sink: cannot open {self._path}: {e.strerror}") from e
        with os.fdopen(fd, "a") as f:
            f.write(body)
        return (1, len(body.encode("utf-8")))


def _check_http_destination(url: str) -> None:
    allowed = [h.strip().lower() for h in
               os.environ.get("MALUDB_LOGSD_HTTP_HOSTS", "").split(",") if h.strip()]
    if not allowed:
        raise SinkError("http sink is disabled (MALUDB_LOGSD_HTTP_HOSTS names no host)")
    u = urllib.parse.urlsplit(str(url))
    if u.scheme not in ("http", "https") or not u.hostname:
        raise SinkError("http sink: destination.url must be an http or https URL")
    host = u.hostname.lower()
    port = u.port or (443 if u.scheme == "https" else 80)
    if "*" not in allowed and host not in allowed and f"{host}:{port}" not in allowed:
        raise SinkError(f"http sink: host {host} is not in MALUDB_LOGSD_HTTP_HOSTS")
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError as e:
        raise SinkError(f"http sink: cannot resolve {host}: {e}") from e
    for info in infos:
        addr = ipaddress.ip_address(info[4][0].split("%")[0])
        if addr.is_link_local:
            raise SinkError(f"http sink: {host} resolves to a link-local address ({addr})")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect would send the batch to a host nobody allowed."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class HttpSink:
    """POST the batch as a single JSON document to destination['url']."""

    def __init__(self, destination: dict[str, Any], secret_value: str | None) -> None:
        url = destination.get("url")
        if not url:
            raise SinkError("http sink requires destination.url")
        _check_http_destination(url)
        self._url = url
        self._opener = urllib.request.build_opener(_NoRedirect)
        self._header_name  = destination.get("auth_header") or "Authorization"
        self._header_value = secret_value
        self._timeout_s    = float(destination.get("timeout_s", 10.0))

    def ship(self, batch: list[dict[str, Any]]) -> tuple[int, int]:
        body = json.dumps({"records": batch}, default=str).encode("utf-8")
        req = urllib.request.Request(
            self._url,
            data=body,
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        if self._header_value:
            req.add_header(self._header_name, self._header_value)
        try:
            with self._opener.open(req, timeout=self._timeout_s) as resp:
                code = getattr(resp, "status", 200)
        except urllib.error.HTTPError as e:
            raise SinkError(f"http sink: HTTP {e.code} {e.reason}") from e
        except urllib.error.URLError as e:
            raise SinkError(f"http sink: {e.reason}") from e
        if code >= 400:
            raise SinkError(f"http sink: HTTP {code}")
        return (1, len(body))
