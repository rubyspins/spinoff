# Spinoff Documentation

Plain-Markdown documentation for the `spin-off` gem (`require "spinoff"`).

- [Getting Started](getting-started.md) — install, connecting, datasets, writes and transactions
- [Queries](queries.md) — lists in pages, and queries built once and run on any connection with values
- [Migrations](migrations.md) — migrations as a literal list, backups before migrating, rolling back, and Sequel's `schema_info`
- [Upgrading and restoring](recovery.md) — the write freeze, a failed upgrade, restoring the backup, two migrators, and when a binary rollback is safe
- [Opening connections](connections.md) — per-connection settings, the options that set them, fork, and caches that follow commits
- [PostgreSQL](postgres.md) — arrays, jsonb, row locks, schemas and notifications
- [Several processes, one database](concurrency.md) — busy errors, bounded waits, and where to retry
- [Models](models.md) — `Spinoff::Model`, associations, joins, validations and hooks
- [Coming from Sequel](coming-from-sequel.md) — the Sequel API next to Spinoff's, and what Spinoff leaves out
- [Coming from ActiveRecord](coming-from-activerecord.md) — Rails 8 ActiveRecord next to Spinoff's models and queries
- [Developing Spinoff](../DEVELOPING.md) — the compiler rules it keeps, verification on both runtimes, and releases
