# Coming from Sequel

| Sequel | Spinoff |
| --- | --- |
| `Sequel.sqlite("app.db")` | `Spinoff.sqlite("app.db")` |
| `DB[:items].where(id: 1)`, `exclude`, `select`, `order`, `limit`, `offset` | Same |
| `Sequel.desc(:price)` | `Spinoff.desc(:price)` |
| `first`, `all`, `each`, `count`, `get`, `empty?`, `insert`, `update`, `delete`, `sql` | Same |
| `where(day: from..to)`, `reverse_order`, `select_map`, `map` | Same |
| `where { price > 100 }` (virtual rows) | `where("price > ?", 100)` |
| `DB.fetch("SELECT … ?", x).all`, `DB.fetch(…).each` (raw SQL) | `DB.fetch_all("SELECT … ?", [x])` returns the rows (an Array, not a dataset: nothing chains); `DB.each_row(sql, [x]) { \|row\| }` streams them |
| `Sequel.lit`, `Sequel.function(:coalesce, …)` as a value | `Spinoff.lit("coalesce(\"category\", ?)", value)` |
| `insert_conflict(target:, update:, update_where:)` | Same; `Spinoff.excluded(:col)` for `Sequel[:excluded][:col]`, and `update_where:` takes `Spinoff.lit` |
| `returning` / `returning(:id, :name)` on `insert`, `update`, `delete` | Same; returns row Hashes (or streams rows and returns `nil` with a block). Requires SQLite 3.35+ or PostgreSQL |
| `join(:users, id: :user_id)`, `left_join` | Same |
| `max`, `min`, `sum`, `group`, `group_and_count`, `having { }` | Same, with `having("count(*) > ?", 1)` |
| `Sequel.function(:min, :at)` in a select | `Spinoff.function(:min, :at)` |
| `Sequel[:t][:c]`, `Sequel[:t].*`, `.as(:name)` | `Spinoff.qualify(:t, :c)`, `Spinoff.all_columns(:t)`, `Spinoff.as(col, :name)` |
| `Sequel.migration` files and `Sequel::Migrator` | `Spinoff.migration(n) { \|schema\| … }` in the same numbered files, an index that requires them, and `Spinoff::Migrator.run(db, Spinoff.migrations)`; continues Sequel's `schema_info`. Up only |
| `create_table(:t) { String :name, null: false }` | `create_table(:t) { \|t\| t.string :name, null: false }` (same SQL as Sequel) |
| Rows keyed by Symbol | Rows keyed by String (`row["name"]`) |
| `Sequel::Model`, `auto_validations`, `timestamps`, `serialization`, `dirty` | `Spinoff::Model` (`require "spinoff/model"`), [docs/models.md](models.md) |
| `Sequel.\|({a: 1}, {b: 2})` | `Spinoff.or({a: 1}, {b: 2})` |
| `Sequel.like(:name, "a%")`, `escape_like` | Same |
| `select(:kind).distinct`, `select_hash`, `select_hash_groups`, `any?`, `table_exists?` | Same |
| `select_map([:id, :name])` | `select_rows(:id, :name)` |
| `order(Sequel.lit("length(ja)"))` | `order(Spinoff.lit("length(\"ja\")"))` |
| `add_foreign_key`, `set_column_allow_null`, `set_column_not_null` in `alter_table` | The same names on `schema`, with the table first |
| `constraint(:kinds, kind: %w[a b])` | `t.check :kinds, kind: %w[a b]` |
| `where(id: dataset)`, `first(slug: "a")`, `as_hash(:id)`, `to_hash_groups(:id)` | Same |
| `transaction(savepoint: true)` | A nested `transaction` is always a savepoint |
| `transaction(mode: :immediate)`, `transaction(rollback: :always)` | `transaction(immediate: true)`, `transaction(rollback: true)` |
| `Sequel::UniqueConstraintViolation` and the other constraint errors | `Spinoff::UniqueConstraintViolation`, ... |
| `Sequel::SerializationFailure` and other "database is locked" errors (`Sequel::DatabaseError`) | `Spinoff::DatabaseBusy`, for every busy or locked case; see [concurrency.md](concurrency.md) |
| `DateTime :at` columns, read as `Time` | `t.datetime :at`; a `Time` is written in UTC, and `Spinoff.time(row["at"])` reads it |
| `TrueClass` columns, read as `true`/`false` | `t.boolean`; rows hold `1` or `0` |
| `Sequel.connect(url, readonly: true)` | `Spinoff.sqlite(path, readonly: true)` |
| Many adapters | SQLite |
