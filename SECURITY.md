# Security policy

## Reporting a vulnerability

Do not open a public issue for a vulnerability. Use GitHub's private
reporting for this repository (Security tab, "Report a vulnerability"), or
write to the maintainer named in `debian/control`.

Say which component is affected (the `maludb_core` extension, the
`maludb_mc2dbd` listener, a service, an SDK), the version
(`SELECT extversion FROM pg_extension WHERE extname = 'maludb_core'`,
`maludb_mc2dbd --version`), and how to reproduce it.

## Supported versions

Fixes are made on `main` and released as a new extension version or package
revision. Databases are supported from extension version 0.102.0 (the
oldest version this tree can upgrade); older ones must be upgraded first.

## What is in scope

- The extension's SQL and C code, its roles, row policies and tenant views.
- The listener: authentication, binding, tool dispatch, upstream HTTP.
- The Debian packages and `scripts/maludb-bootstrap`.

The services under `services/`, the CLI and the SDKs are source-only and
not packaged; reports are welcome, fixes there carry no release promise.

Past findings and their fixes are recorded in `CHANGELOG.md` under
"Security".
