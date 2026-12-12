# Upgrading and restoring a database

Migrations only go up. The way back from a failed or regretted upgrade is the copy that
`Migrator.run(..., backup:)` writes before it changes anything. This runbook is
rehearsed by `test/recovery_test.rb` on CRuby, with Sequel as the old app, and by
`probe/recovery.rb` on CRuby, native FFI and bundled SQLite. Both use the database in
`probe/fixtures/sequel_app.rb`, which Sequel migrated and filled: a foreign key, a unique
index, a trigger, Unicode, NULL and binary values, plus rows still in the WAL.

## Before the upgrade: freeze writes

A backup holds only the rows committed before it was taken. The app's writes during and
after the upgrade go to the upgraded database and are lost when you restore. So:

1. **Stop every writer.** Stop the app and its workers, or switch them to read-only.
   Nothing may write between the backup and the end of the upgrade, or until you decide
   not to restore.
2. **Let one process migrate.** That is normally the new release's binary, before it
   serves. Two processes running the same migrations at once are safe: each migration
   runs in an immediate transaction that reads the version again, so the second process
   waits, then skips what the first committed. Give both a `busy_timeout` longer than the
   slowest migration, or the second gets `Spinoff::DatabaseBusy`. In 0.8.3 and earlier two
   runners could apply a migration twice, fail on the duplicate or leave the wrong
   version.
3. **Back up to a new path:**

   ```ruby
   Spinoff::Migrator.run(DB, Spinoff.migrations, backup: "#{path}.pre-#{Time.now.to_i}")
   ```

   The copy is `VACUUM INTO`: one consistent file that includes rows still in the WAL. It
   is written only when a migration is pending. The path must not exist yet.

## When a migration fails

Each migration commits on its own. When one fails, the earlier ones in the same run stay
committed, the failing one is rolled back completely (a table rebuild included), and the
error says so:

```
migration 4 failed: NOT NULL constraint failed: books_rebuilt.isbn
(Spinoff::NotNullConstraintViolation); the database is at migration 3, and its copy from
before migrating is …/app.db.pre-upgrade
```

The database is consistent at the version it names. Foreign keys are switched back on
for the connection. Choose one of two ways on:

- **Fix forward.** Ship a corrected migration with the same number, then run the upgrade
  again. Migrations already applied are skipped.
- **Restore.** Do this when the new release must not run, or the committed migrations
  must not stay.

## Restore

1. Stop every process that has the database open, and close every handle.
2. Copy only the backup file into a clean place: a new directory, or the old path after
   moving the old `app.db`, `app.db-wal` and `app.db-shm` aside. A stale `-wal` or `-shm`
   next to the restored file would be replayed into it. The drill checks that the
   directory holds `app.db` alone before opening it.
3. Check it before starting anything:

   ```sh
   sqlite3 app.db "PRAGMA integrity_check"      # ok
   sqlite3 app.db "PRAGMA foreign_key_check"    # no rows
   sqlite3 app.db "SELECT version FROM schema_info"
   ```

4. Start the previous release. In the drill the old app reads every row: the WAL-only
   ones, Unicode, NULL, blobs and the AUTOINCREMENT counters. Its trigger still fires,
   Sequel reports the database current, and its inserts work.
5. Upgrade again later with a corrected release, with a new backup path. Running the
   same upgrade twice is a no-op: the second run applies nothing and writes no copy.

Rows written to the upgraded database after the backup are not in the restored copy.
Keep the failed database (step 2's moved files) until you have copied out anything
written after the freeze ended.

## Rolling the binary back without restoring

The previous binary can run on the new schema only when every change is additive for
it. That is the expand/contract pattern:

- **Expand.** Add nullable columns, columns with defaults, and new tables. The old
  release ignores them. In the drill, after migration 3 (a nullable `isbn`), the old
  release's insert still works.
- **Use.** The next release reads and writes the new parts.
- **Contract.** Only once no running release depends on the old shape, drop columns or
  add constraints. In the drill, migration 4 makes `isbn` NOT NULL. From then on the old
  release's insert fails with `NotNullConstraintViolation`, so going back means restoring.

Plan an upgrade so that the release you may roll back to survives every migration up to
the contract step.

## Supported runtimes

| | CRuby (sqlite3 gem) | Native, FFI (system libsqlite3) | Native, bundled SQLite |
|---|---|---|---|
| Restore drill | ✓ `test/recovery_test.rb`, `probe/recovery.rb` | ✓ `bin/probe` | ✓ `bin/probe --bundled-sqlite` |
| Two migrators racing | ✓ | ✓ | ✓ |

Every migration operation in the drill is supported on all three: `add_column`, `run`,
`set_column_not_null` (a table rebuild with its indexes and triggers) and `create_table`.
