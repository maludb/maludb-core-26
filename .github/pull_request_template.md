## What and why

## How it was tested

- [ ] `make installcheck` (all `pg_regress` targets)
- [ ] `make -C mc2dbd test` when the listener changed
- [ ] `scripts/maludb-check-upgrade-path` when `sql/extension` changed
- [ ] `scripts/maludb-check-doc-consistency`

## Schema change?

- [ ] No
- [ ] Yes: a delta script, the regenerated full install script, `Makefile` `DATA`,
      `maludb_core.control`, `CHANGELOG.md`, `debian/changelog`
