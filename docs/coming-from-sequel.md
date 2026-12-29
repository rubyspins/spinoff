# Coming from Sequel

After `require "spinoff/sql"`, the expression helpers can be written `SQL[:price]`, `SQL.desc(:price)`
and so on.

| Sequel | Spinoff |
| --- | --- |
| `Sequel.sqlite("app.db")` | `Spinoff.sqlite("app.db")` |
| `DB[:items].where(id: 1)`, `exclude`, `select`, `order`, `limit`, `offset` | Same |
| `Sequel.desc(:price)` | `Spinoff.desc(:price)` |
| `first`, `all`, `each`, `count`, `get`, `empty?`, `insert`, `update`, `delete`, `sql` | Same |
| `where(day: from..to)`, `reverse_order`, `select_map`, `map` | Same |
| `where { price > 100 }` (virtual rows) | `where(Spinoff[:price] > 100)` |
| `Sequel[:stock] - 1`, `(a > 1) & (b < 2)`, `Sequel.case({cond => value}, default)` | `Spinoff[:stock] - 1`, the same `&` and `\|`, `Spinoff.case({cond => value}, default)`; `{a: 1}` instead of `Sequel[:a] =~ 1` |
| `DB.fetch("SELECT … ?", x).all`, `DB.fetch(…).each` (raw SQL) | `DB.fetch_all("SELECT … ?", [x])` returns the rows (an Array, not a dataset: nothing chains); `DB.each_row(sql, [x]) { \|row\| }` streams them |
| `Sequel.lit`, `Sequel.function(:coalesce, …)` as a value | `Spinoff.lit`, `Spinoff.function(:coalesce, :stock, 0)`. A String argument names a column: pass text as `Spinoff.lit("?", text)` |
| `Sequel.cast(:price, String)` | `Spinoff.cast(:price, :text)`, with the SQL type's name |
| `insert_conflict(target:, update:, update_where:)` | Same; `Spinoff.excluded(:col)` for `Sequel[:excluded][:col]`, and `update_where:` takes `Spinoff.lit` |
| `returning` / `returning(:id, :name)` on `insert`, `update`, `delete` | Same; returns row Hashes (or streams rows and returns `nil` with a block). Requires SQLite 3.35+ or PostgreSQL |
| `multi_insert(hashes)` / `import(cols, rows)` | Same; splits at the dialect bind limit inside one transaction, works with `insert_conflict` and `returning` |
| `DB.after_commit` / `DB.after_rollback` | Same names; savepoint-aware (a rolled-back savepoint never runs `after_commit`) |
| `paged_each(rows_per_fetch:)` | Same; pages by the `ORDER BY` columns, never `OFFSET`. End the order with a unique key (`order(:price, :id)`) or ties are skipped; a `ModelDataset` adds its primary key itself |
| `extension :pagination`, `paginate(2, 25)` | `page(2, per: 25)`, and `after(row)` for long lists. See [Lists in pages](queries.md#lists-in-pages) |
| `many_to_many` | Same (`join_table:`, `left_key:`, `right_key:`, `order:`), with single-query `eager` loading |
| `select(ds.as(:n))`, `select(Sequel.case(…).as(:n))` | Same |
| `union`, `exists`, `avg`, `last` | Same (`union(other, all: true)`, `where(ds.exists)`, `avg(:col)`, `last` / `last(n)`) |
| `with`, `with_recursive`, `.over(...)` | Same (`with(:cte, ds)`, `with_recursive`, `Spinoff.function(:row_number).over(partition:, order:, frame:)`) |
| `plugin :optimistic_locking` | `optimistic_locking` (default `:lock_version`) on `Spinoff::Model`; raises `Spinoff::StaleObject` |
| `enum` / scopes | `enum :status, [:draft, :open]` or `{low: 0, high: 1}` (`where_enum`, `enum?`); use class methods for scopes |
| Schema dump and `down` migrations | `Spinoff::Schema.dump(db)` / `dump_sql(db)`; optional `down:` proc on `Spinoff.migration` with `Migrator.run(target:)` |
| `join(:users, id: :user_id)`, `left_join` | Same; a value is a column, `{other_table: :column}` or `Spinoff.lit` without binds |
| `join(:users, {id: :author_id}, table_alias: :author)` | Same |
| `max`, `min`, `sum`, `group`, `group_and_count`, `having { }` | Same, with `having("count(*) > ?", 1)` |
| `Sequel.function(:count).*.filter(a: 1)` | `Spinoff.function(:count).filter(a: 1)` in `having` |
| `Sequel.function(:min, :at)` in a select | `Spinoff.function(:min, :at)` |
| `Sequel[:t][:c]`, `Sequel[:t].*`, `.as(:name)` | `{t: :c}`, `{t: :*}`, `{t: {c: :name}}` in `select` and `order`, `where(t: {c: 1})`; or `Spinoff.qualify(:t, :c)`, `Spinoff.all_columns(:t)`, `Spinoff.as(col, :name)` |
| `insert_conflict(:ignore)`, `insert_ignore` | `insert_conflict` with no arguments |
| `ds.prepare(:select, :name)` with `:$arg` | `ds.where(id: Spinoff::ARG).query`, [docs/queries.md](queries.md) |
| `Sequel.migration` files and `Sequel::Migrator` | `Spinoff.migration(n) { \|schema\| … }` in the same numbered files, an index that requires them, and `Spinoff::Migrator.run(db, Spinoff.migrations)`; continues Sequel's `schema_info`. Up only |
| `create_table?(:t) { … }` | `create_table?(:t) { \|t\| … }`: `IF NOT EXISTS`, for the table and each index |
| `create_table(:t) { String :name, null: false }` | `create_table(:t) { \|t\| t.string :name, null: false }` (same SQL as Sequel), on the database or in a migration |
| Rows keyed by Symbol | Rows keyed by String (`row["name"]`) |
| `Sequel::Model`, `auto_validations`, `timestamps`, `serialization`, `dirty` | `Spinoff::Model` (`require "spinoff/model"`), [docs/models.md](models.md) |
| `Sequel.\|({a: 1}, {b: 2})` | `Spinoff.or({a: 1}, {b: 2})` |
| `Sequel.like(:name, "a%")`, `escape_like` | Same |
| `Sequel.ilike(:name, "a%")` | `Spinoff.ilike(:name, "a%")` |
| `for_update`, `for_share`, `skip_locked`, `nowait` | Same |
| `DB.with_advisory_lock(1, wait: true) { DB.transaction { … } }` | `DB.transaction { DB.advisory_lock("name"); … }`, held until it commits |
| `Sequel[:auth][:users]` as a table | `Spinoff.qualify(:auth, :users)` |
| `Sequel.pg_array(list)`, `Sequel.pg_jsonb(hash)` | The Array or Hash itself; `Spinoff.json(list)` for a JSON array |
| `Sequel.pg_jsonb_op(:data).get_text("kind")`, `.contains(…)` | `Spinoff.json_at(:data, :kind)`, `Spinoff.contains(:data, …)` |
| `DB.listen(:jobs, loop: true) { \|channel, pid, payload\| }`, `DB.notify(:jobs, payload: "x")` | The same `listen`; `DB.notify(:jobs, "x")` |
| `select(:kind).distinct`, `select_hash`, `select_hash_groups`, `any?`, `table_exists?` | Same |
| `select_map([:id, :name])` | `select_rows(:id, :name)` |
| `order(Sequel.function(:length, :ja))` | `order(Spinoff.function(:length, :ja))` |
| `add_foreign_key`, `set_column_allow_null`, `set_column_not_null` in `alter_table` | The same names on `schema`, with the table first |
| `constraint(:kinds, kind: %w[a b])` | `t.check :kinds, kind: %w[a b]` |
| `where(id: dataset)`, `first(slug: "a")`, `as_hash(:id)`, `to_hash_groups(:id)` | Same |
| `transaction(savepoint: true)` | A nested `transaction` is always a savepoint |
| `transaction(mode: :immediate)`, `transaction(rollback: :always)` | `transaction(immediate: true)`, `transaction(rollback: true)` |
| `Sequel::UniqueConstraintViolation` and the other constraint errors | `Spinoff::UniqueConstraintViolation`, ... |
| `Sequel::SerializationFailure` and other "database is locked" errors (`Sequel::DatabaseError`) | `Spinoff::DatabaseBusy`, for every busy or locked case; see [concurrency.md](concurrency.md) |
| `DateTime :at` columns, read as `Time` | `t.datetime :at`; a `Time` is written in UTC, and `Spinoff.time(row["at"])` reads it |
| `TrueClass` columns, read as `true`/`false` | `t.boolean`; rows hold `1` or `0`. Ruby treats `0` as true, so test `row["sold"] == 1`. Models give `true` and `false` |
| `Sequel.connect(url, readonly: true)` | `Spinoff.sqlite(path, readonly: true)` |
| Many adapters | SQLite, and experimental PostgreSQL |
