# Migrations

One file per migration, numbered, as in Sequel:

```ruby
# db/migrations/001_create_users.rb
Spinoff.migration(1) do |schema|
  schema.create_table(:users) do |t|
    t.primary_key :id
    t.string :name, null: false
    t.index :name
  end
end
```

```ruby
# db/migrations/002_add_avatar.rb
Spinoff.migration(2) { |schema| schema.add_column(:users, :avatar, :string) }
```

A native binary has no directory to read, so an index names the files for the compiler, and the
binary migrates its own database before it serves:

```ruby
# db/migrations.rb
require_relative "migrations/001_create_users"
require_relative "migrations/002_add_avatar"
```

```ruby
Spinoff::Migrator.run(DB, Spinoff.migrations)       # => 2; each migration in its own transaction
Spinoff::Migrator.ahead?(DB, Spinoff.migrations)    # a newer release already migrated this database
```

Have a test catch a file the index forgot: `assert_empty Spinoff::Migrator.missing("db/migrations")`.

Any list of `Spinoff::Migration.new(1) { |schema| ... }` works in place of `Spinoff.migrations`, for
a process that holds several databases.

Migrations only go up. The way back is a backup: give `run` a path and, when at least one
migration is pending, it first writes a consistent copy of the database there (`VACUUM INTO`;
the path must not exist yet). If a migration fails, the `MigrationError` names that copy:

```ruby
Spinoff::Migrator.run(DB, Spinoff.migrations, backup: "#{path}.pre-#{Time.now.to_i}")
```

To roll a release back, stop the app, restore the copy and start the previous binary. To roll
back without restoring, change the schema expand/contract: add columns and tables in one
release, start using them in the next, and drop the old ones only once no running release reads
them, so the previous binary still runs on the new schema. [recovery.md](recovery.md) is the
rehearsed runbook: the write freeze, a failed upgrade, the restore and when a binary rollback
is safe.

One process should migrate, normally the new release before it serves. A second one running
the same migrations at the same time waits for each migration's immediate transaction and then
skips what the first committed; give both a busy_timeout longer than the slowest migration.

The version is Sequel's `schema_info.version`, and `create_table` writes the SQL Sequel
writes for SQLite. A database Sequel migrated therefore carries on: give each Spinoff
migration its Sequel file's number, and only the newer ones run. Checked against ballet's
nine Sequel migrations: same columns, indexes and foreign keys. Migrations only go up.

## Changing a table

SQLite can add, drop and rename a column, but not change one. `schema.set_column_allow_null(:edits,
:word_id)` and `set_column_not_null` rebuild the table the way SQLite documents: a new table, the
rows, then the new one in the old one's place, with its indexes and triggers.

Foreign keys are therefore off while migrations run. Each migration is checked as a whole
(`PRAGMA foreign_key_check`) before it commits, and one that breaks a reference is undone. A
delete in a migration does not cascade: delete the rows that refer to it as well.
