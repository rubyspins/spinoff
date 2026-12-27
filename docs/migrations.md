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

A migration can carry a `down:` step; `run` with a lower `target:` runs those steps, newest first,
and changes nothing when one is missing:

```ruby
Spinoff.migration(2, down: ->(schema) { schema.drop_column(:users, :avatar) }) do |schema|
  schema.add_column(:users, :avatar, :string)
end

Spinoff::Migrator.run(DB, Spinoff.migrations, target: 1)
```

A `down:` step cannot bring back deleted data. For that, take a backup: give `run` a path and, when at
least one migration is pending, it first writes a consistent copy of the database there (`VACUUM INTO`;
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
migration its Sequel file's number, and only the newer ones run.

## Text that ignores case

`collate:` sets how a text column compares, sorts and keeps its unique index:

```ruby
t.string :username, null: false, unique: true, collate: "NOCASE"   # SQLite: NOCASE, RTRIM or BINARY
```

`NOCASE` ignores case for ASCII letters only. PostgreSQL takes the name of a collation the database has. It has
none that ignores case until a migration makes one, which then covers every alphabet:

```ruby
schema.run("CREATE COLLATION ignore_case (provider = icu, locale = 'und-u-ks-level2', deterministic = false)")
schema.add_column(:users, :username, :string, collate: :ignore_case)
```

## Changing a table

These operations work on an existing table, each inside the migration's transaction:

```ruby
Spinoff.migration(2) do |schema|
  schema.add_column(:items, :sku, :string)               # null:, default: and collate: as in create_table
  schema.add_index(:items, :sku, unique: true)            # name: defaults to items_sku_index
  schema.add_foreign_key(:items, :supplier_id, :suppliers) # always nullable on an existing table
  schema.rename_column(:items, :qty, :quantity)
  schema.drop_column(:items, :legacy)
  schema.drop_index(:items, :sku)
  schema.rename_table(:items, :products)
end
```

A unique index allows any number of NULLs, so rows that existed before a new unique column
can keep NULL there. Inserting a duplicate raises `Spinoff::UniqueConstraintViolation`. Rescue
it around the insert to answer "already taken" (a 409 in an HTTP app); the index decides
races, so do not check first and insert after.

`Spinoff::Migrator.run(db, migrations, target: 1)` stops after migration 1. A test can migrate
a throwaway database part way, add rows as an older release wrote them, then run the rest:
that is how to test an upgrade.

SQLite can add, drop and rename a column, but not change one. `schema.set_column_allow_null(:edits,
:word_id)` and `set_column_not_null` rebuild the table the way SQLite documents: a new table, the
rows, then the new one in the old one's place, with its indexes and triggers.

Foreign keys are therefore off while migrations run. Each migration is checked as a whole
(`PRAGMA foreign_key_check`) before it commits, and one that breaks a reference is undone. A
delete in a migration does not cascade: delete the rows that refer to it as well.

## Without the Migrator

A small file of an app's own can make its table wherever it opens it. `create_table?` creates only
what is missing, so several processes may do it at once:

```ruby
db.create_table?(:notices) do |t|
  t.primary_key :id
  t.text :body, null: false
end
```

An app with migrations of its own, numbered in SQLite's `user_version`, has what they need:

```ruby
db.without_foreign_keys do                       # off for the block, then as before
  db.transaction(immediate: true) do
    MIGRATIONS.drop(db.user_version).each { |sql| db.run(sql) }
    db.user_version = MIGRATIONS.size
    raise "a row refers to nothing" if db.foreign_key_violations.any?
  end
end
```

`user_version`, `without_foreign_keys` and `foreign_key_violations` are for SQLite; PostgreSQL raises `ArgumentError`.
