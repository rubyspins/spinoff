# Changelog

Spinoff follows [Semantic Versioning](https://semver.org). The version lives in
`lib/spinoff/version.rb` as `Spinoff::VERSION`, and each release is tagged `vX.Y.Z`. Before
1.0.0 a minor release may change the API; from 1.0.0 only a major release may.

## [Unreleased]

## [0.17.4] - 2027-01-02

### Fixed

- A model's `new`, `set` and `update` take any object whose `each` yields names and values, also natively. There `Book.new(params)` with the params of a Road controller ended in a segmentation fault.

## [0.17.3] - 2027-01-01

### Fixed

- Programs with models build on Spinel's 2026.12.22.1 release. Its compiler refused `Spinoff::Model.problems`.

## [0.17.2] - 2027-01-01

- The gem contains its guides, in `docs/`, so people and coding agents can read the ones for the installed version offline.

## [0.17.1] - 2026-12-31

- The gem's files have no `# frozen_string_literal: true`: run Ruby with `--enable-frozen-string-literal` to freeze string literals, as Spinel does. Neither do new model files and `Schema.dump`.

## [0.17.0] - 2026-12-30

### Added

- `page(number, per: 25)` on datasets and models: one page of an ordered list as a `Spinoff::Page`, with `next_page`,
  `previous_page`, and `total` and `last_page`, which count only when asked.
- `after(row)`, or `after` with a value for each column of the order: the rows that follow, found by key and never by `OFFSET`.

### Changed

- `paged_each` on an order of several columns starts each batch from an index on them, where it read from the start before.
- String literals are frozen in every file on CRuby too, as they always are on Spinel.
- Needs Ruby 3.4 or later. Ruby 3.2 has reached the end of its life, and 3.3 does in March 2027.

## [0.16.1] - 2026-12-28

- The code is formatted with [spin-lint](https://github.com/rubyspins/spin-lint). The gem's behavior does not change.

## [0.16.0] - 2026-12-27

### Added

- Validation helpers to call from `Model#validate`, with Rails' default messages and `message:` overrides:
  `validates_presence`, `validates_length` (`minimum:`, `maximum:`, `is:`, `in:`/`within:`), `validates_format`
  (`with:`, `without:`), `validates_inclusion` (`in:`/`within:`), `validates_numericality` (`only_integer:`,
  comparisons, `in:`, `odd:`, `even:`), `validates_uniqueness` (own-row exclusion including composite keys,
  `scope:`, `case_sensitive:`), and `validates_confirmation` (adds errors on `:"#{column}_confirmation"`,
  accepts `value:` for non-column attributes).
- `try_save` on `Spinoff::Model`: `save` that answers `false` for a refused record instead of raising `ValidationFailed`.
- `collate:` on `string`, `text`, `column`, `foreign_key` and `add_column`: `NOCASE`, `RTRIM` or `BINARY` on SQLite, any
  of the database's collations on PostgreSQL. `Schema.dump` keeps it.
- `Spinoff::ReadCache` (`require "spinoff/read_cache"`): values read from the database, kept in the process until anyone
  commits.

### Fixed

- `set_column_allow_null` and `set_column_not_null` on SQLite read tables whose SQL has comments, `[names]` with commas or
  names with spaces.
- `Schema.dump`, and `dump_sql` on PostgreSQL, keep the collation of an index that differs from its column's.
- `ModelEmitter` reads `datetime(6)`, which Rails writes on SQLite, as `:datetime` instead of `:text`, so the model gets
  `timestamps`.

## [0.15.0] - 2026-12-27

### Added

- `previous(:column)` on `Spinoff::Model`: the value before the last save, as ActiveRecord's `column_previously_was`.

## [0.14.0] - 2026-12-26

### Added

- Association-driven `joins`, `left_joins` (`left_outer_joins`) and `distinct` on `Spinoff::Model` and
  `ModelDataset`, supporting nested hashes like `Order.joins(:customer, line_items: :product)`. Bare column names in
  `ModelDataset` `where`, `exclude` and `order` automatically qualify with the model's table, and declared enum labels
  work directly in `where`/`exclude`.
- Direction-hash `order(placed_at: :desc)` and `order(orders: {placed_at: :desc})` on `Dataset` and `ModelDataset`
  (keeping `{table => :column}` backward-compatible), plus `reorder`, `to_a`, `pluck`, `pick`, and `where.not`.
- ActiveRecord 8 ergonomics on `Spinoff::Model` and `ModelDataset`: `belongs_to`, `has_many`, `has_one` macros (with
  inferred `class_name` and `foreign_key`), `where.associated`, `where.missing`, `find`, `find_by`, `find_by!`, `sole`,
  `find_sole_by` (`Spinoff::SoleRecordExceeded`), `exists?`, `ids`, `excluding`, `group`, `having`, `includes`/`preload`,
  and `find_each`.
- `Model.from` and `ModelDataset#query` (`Spinoff::ModelQuery`) for prebuilt reusable model queries with single-pass
  hydration, plus `Spinoff::Arg#<=>` so `Spinoff::ARG..`, `..Spinoff::ARG` and `Spinoff::ARG..Spinoff::ARG` work in ranges.
- Model hooks that run once the outermost transaction commits, and never after a rollback: `after_create_commit`,
  `after_update_commit`, `after_destroy_commit` and `after_commit`.
- `dependent: :destroy` on `has_many`, `has_one`, `one_to_many` and `one_to_one` (destroys children one by one
  with their own hooks after `before_destroy` and inside the same transaction, cycle-safe; refuses other values
  and `belongs_to`).
- RBS signatures in `sig/spinoff.rbs` for `Spinoff::Model` (instance methods), `ModelDataset`, `ModelQuery`,
  `ModelWhereChain`, `Errors` and model exceptions.

### Changed

- `Model#valid?` now always runs `validate` alongside column checks so every error shows at once (write `validate`
  rules nil-safe). When `validate` adds its own error on a missing `null: false` column or its `belongs_to`
  association, the generic `"is not present"` message is omitted.
- `Dataset#update`, `Dataset#delete` (and their `ModelDataset` counterparts) now raise `ArgumentError` when `limit`
  or `offset` is set, instead of silently updating or deleting every matching row. Select the primary keys first
  (e.g. `where(id: select_map(:id)).delete`).
- `Model.[]` / `with_pk!` / `find` validate key count and reject Array values instead of silently returning one row;
  `where(nil)` raises `ArgumentError` (only no-arg `where` starts a `WhereChain`); `ModelDataset#where`/`exclude`
  reject `Spinoff::Model` record values with an error pointing to `.id`; `ModelDataset#exists?` accepts a single
  primary key value; `ModelDataset` joins refuse two associations targeting the same table and self-joins (including
  `where.missing`/`where.associated`), and `left_joins` followed by `joins` on the same association upgrades to an
  inner join.
- Cached per-statement column names and column-index maps, backed loaded `Spinoff::Model` records with flat value
  arrays to avoid per-row Hash allocation, avoided redundant statement resets and LRU re-insertions on repeated hits,
  cached `Model` join clauses and qualified columns, replaced hot `Dataset#copy` calls with direct construction, and
  streamlined `Model.load` with lazy `@errors`/`@changed`/`@related`.

### Fixed

- `valid?` on a new model with `timestamps` no longer reports `null: false` `created_at` and `updated_at` as missing:
  `save` fills them.

## [0.13.1] - 2026-12-25

### Changed

- Models and typed date columns build with Spinel's bundled sqlite3 package too (`-D SPINOFF_BUNDLED_SQLITE`),
  on rubyspins/spinel `7783a8c658` or later, which CI now uses.

## [0.13.0] - 2026-12-25

### Added

- `select` takes expressions that hold values, `select(:id, Spinoff.case({{status: "sold"} => 0}, 1).as(:open))`, and
  a subquery `as(:name)` may hold them too. Both were refused, so a constant had to be written as SQL.
- `join` takes a number, `true`, `false` or `Spinoff::ARG` as a value, `join(:seats, room_id: :id, seat: 0)`, and an
  expression with values, `kind: Spinoff.lit("?", "Item")`. A reusable query takes its values in the order of the
  SQL: `SELECT`, `JOIN`, `WHERE`, `ORDER BY`.
- `create_table?`, on the database and in a migration: creates what is missing of a table and its indexes.
- For SQLite: `db.user_version` and `db.user_version = 3`, `db.without_foreign_keys { }`, which has them on again
  afterwards, and `db.foreign_key_violations`. See [docs/migrations.md](docs/migrations.md#without-the-migrator).

## [0.12.1] - 2026-12-23

### Added

- `Spinoff.sqlite` takes `cache_size:`, `mmap_size:`, `temp_store:` and `locking_mode:`. See
  [docs/connections.md](docs/connections.md).
- `Dataset#json_query("posts")`: a reusable query that answers `{"posts":[...]}` as text the database writes, with no
  Ruby object for a row. See [docs/queries.md](docs/queries.md#answers-as-json).
- `Dataset#as`: a subquery as a selected value, `posts.select(:id, likes.as(:like_count))`, as in Sequel.

### Fixed

- `where(post_id: Spinoff.qualify(:posts, :id))` compares two columns, and an expression or `Spinoff.lit` as a value
  compares with it. The name or the object was bound as text, so nothing matched.

## [0.12.0] - 2026-12-23

### Added

- `Spinoff::Connections` (`require "spinoff/connections"`): the connections of an app with
  threads. `db` is this thread's; `write { }` runs a transaction, and `db` is its connection
  meanwhile: with SQLite the process's one writing connection, whose waiting threads share a
  commit, and with PostgreSQL the thread's own, where writers that give the same name take
  turns. See [docs/concurrency.md](docs/concurrency.md).
- `require "spinoff/sql"` defines `SQL`, a shorter name for `Spinoff` in query expressions:
  `where(SQL[:price] > 100).order(SQL.desc(:price))`. `require "spinoff"` alone does not.
- `Spinoff::LIST`: an Array of any length as one value of a reusable query,
  `Spinoff.from(:users).where(id: Spinoff::LIST).query`. See [docs/queries.md](docs/queries.md).
- PostgreSQL ([docs/postgres.md](docs/postgres.md)): Arrays and Hashes bind as arrays and JSON;
  `Spinoff.array`, `Spinoff.json`, `Spinoff.contains`; row locks with `for_update`, `for_share`,
  `skip_locked` and `nowait`; tables in another schema, `db[Spinoff.qualify(:auth, :users)]`;
  `db.listen` and `db.notify`; `jsonb`, `json`, `uuid`, `timestamptz` and `array` columns, any other
  type as `Spinoff.lit("mood")`, and `index(using: :gin)`; `:text_array` and `:integer_array` in models.
- `having` takes what `where` does, and `Spinoff.function(:count).filter(status: "sold")` counts
  some of the rows. A condition's Hash may have an expression as a key.
- `Spinoff.function(:max, a, b)` is `greatest` on PostgreSQL, and `min` is `least`.
- `db.database_type`, `:sqlite` or `:postgres`.
- `db.data_version`, an Integer that changes when another connection commits, for caches, and
  `Spinoff::DataVersion` (`require "spinoff/data_version"`), which keeps one connection for it
  per process.
- `db.advisory_lock(name)` in a transaction: one at a time for code that looks and then
  writes. Nothing on SQLite, where `immediate: true` does that.
- `db.reset_primary_key_sequence(table)` after rows are inserted with ids of their own, and
  `db.last_insert_id` on PostgreSQL.
- `Spinoff.ilike`, a `like` that matches any case, and `Spinoff.json_at`, a value inside a JSON
  column, on both databases.
- `Spinoff.cast(value, type)`: `CAST(value AS type)`.
- `Spinoff::SharedWriter`: one writing connection for a process, whose waiting threads share a
  commit. Each block runs on its own thread, in turn; an error undoes only its own writes;
  `transaction` returns once the shared commit is done, and raises if it failed. See
  [docs/concurrency.md](docs/concurrency.md).
- `Database#checkpoint(truncate_above: 2048)` copies the write-ahead log back into the
  database and reclaims the file, away from requests: a PASSIVE pass, then a TRUNCATE under
  the connection's `write_lock` once the log is longer than that. Returns the log's length
  in pages.
- `autocheckpoint:` in `Spinoff.sqlite` sets `PRAGMA wal_autocheckpoint`, so the connections
  serving requests can leave the copying to a checkpointer. See
  [docs/concurrency.md](docs/concurrency.md).
- `write_lock: :file` in `Spinoff.sqlite` (and `Spinoff::FileWriteLock`): one writer at a
  time across the processes sharing a database file, through an `flock` on
  `path + "-writer"`, so a waiting writer sleeps in the kernel instead of SQLite's busy
  handler, which on CRuby stops every other thread of its process. One lock per path per
  process (`Spinoff.file_write_lock`), safe across `fork`, released when a process dies, and
  taken exactly where a `Mutex` `write_lock` is. See
  [docs/concurrency.md](docs/concurrency.md).

### Fixed

- `Spinoff::SharedWriter` keeps the pages its savepoints may restore in memory. SQLite wrote them to a
  temporary file, dozens of small writes for each shared commit, while every other writer waited.
- `Spinoff::SharedWriter#close` commits what other threads are waiting for before it closes. Called while they
  shared a transaction, it could take the turn with that transaction open, and they waited for ever.
- PostgreSQL times read back as they were written, `2026-01-01 00:00:00.000000`, not without their
  trailing zeros.
- In `insert_conflict(update:)`, a column in an expression is the table's own, which PostgreSQL
  refused as ambiguous.
- `Spinoff::FileWriteLock` hands out turns in the order they were asked for. `flock` lets go
  of the GVL, so with a plain Mutex a thread writing in a loop was back asking for the lock
  before a woken waiter ran, and a checkpointer could wait behind busy workers for ever.

## [0.11.0] - 2026-12-21

- `create_table`, `drop_table` and `add_index` on a database, with the migrations' table
  builder: `DB.create_table(:items) { |t| t.primary_key :id }`.
- Columns by table after a join: `where(users: {role: 0})`,
  `select(items: :*, users: {name: :owner})`, `order(users: :name)`, `reverse_order` and `group`.
- `join` and `left_join` take `table_alias:`, `{other_table: :column}` and SQL without binds
  as a value, and `{}` for every pair.
- Reusable queries: `Spinoff.from(:t).where(id: Spinoff::ARG).query` (or `dataset.query`) writes
  the SQL once, and runs on any connection with values: `all`, `each`, `first`, `get`,
  `select_map`, `select_rows`, `count`, `any?` and `empty?`. It can be a constant shared by
  threads that each hold their own connection ([docs/queries.md](docs/queries.md)).
- `empty?`, `any?` and `none?` run `SELECT 1 ... LIMIT 1` on the dataset's own tables
  (`Dataset#exists_sql`), and wrap the query only where its rows are not those of its
  `WHERE`: group, having, limit, offset, union, CTE or a selected function.
- `write_lock:` on `Spinoff.sqlite` and `Database.new`: a `Mutex` the connections of one
  process share. An outermost `transaction(immediate: true)` holds it from `BEGIN` to `COMMIT`,
  and a single `insert`, `update` or `delete` while it runs, so
  threads take turns at once instead of waiting in SQLite's busy handler
  ([docs/concurrency.md](docs/concurrency.md)).
- Each connection keeps at most 256 prepared statements, least recently used first, and
  finalizes the oldest past that. Before, it kept one per distinct SQL text until it closed,
  so an app that wrote values into its SQL grew without limit. Change the cap with
  `statement_cache_size:` on `Spinoff.sqlite` and `Spinoff.postgres`, or
  `Database#statement_cache_size=`. A statement a running query is still stepping is never
  finalized. `Database#cached_statement_count` reports the current size.
- RBS signatures in `sig/spinoff.rbs` for the stable API (the SQLite connection and its
  statements, `Database`, `Dataset`, expressions, errors, migrations and the schema
  builder), shipped in the gem. CI validates them with `rbs`, and `bin/probe --rbs` builds
  the FFI probes with them under Spinel's `--strict-rbs` and `-DSP_RBS_CHECK`, compared
  with CRuby byte for byte. `Spinoff::Model` and the PostgreSQL driver have no
  signatures yet.
  Bind arrays are declared `untyped`: natively, an `Array[untyped]` parameter refused an
  Array of one type with `NoMethodError` when the connection's class was only known at run
  time, as in an app that keeps a connection per thread in a Hash.
- `Dataset#count` and `Migrator.current` return `.to_i` of what they read, and the SQLite
  dialect binds an Integer with `.to_i`, so native code keeps them typed. Their values are
  unchanged.

## [0.10.0] - 2026-12-18

- Natively, other threads keep running while SQLite waits for a lock: `sqlite3_step` and
  `sqlite3_exec` leave Spinel's world, as the PostgreSQL calls do. Before, a thread in a
  busy wait held up the garbage collector, and the thread holding the lock with it, until
  the wait ran out with "database is locked".
- Add expressions, shaped like Sequel's: `Spinoff[:column]` with `+ - * /`, `> >= < <=`, `&` and `|`,
  and `Spinoff.case(conditions, default)`. `Spinoff.function` also takes values and expressions.
  Use them in `where`, `update`, `insert` and `order`: `update(stock: Spinoff[:stock] - 1)`.

## [0.9.1] - 2026-12-17

- Add a Spin package manifest and root loaders for `spinoff`, `spin-off`, SQLite,
  migrations, models and PostgreSQL. RubyGems users keep the same require paths.

## [0.9.0] - 2026-12-16

The first stable release on RubyGems. It includes everything from the 0.8.5 prereleases.

### Added

- `Dataset#returning(*columns)` on `insert`, `insert_conflict`, `update` and `delete` (SQLite 3.35+ and PostgreSQL), matching Sequel's behavior: `returning` appends `RETURNING *` and `returning(:id, ...)` appends quoted columns or identifiers (`Spinoff.as`, `Spinoff.qualify`, `Spinoff.function`), returning an Array of row Hashes (or streaming rows and returning `nil` when given a block). Solves reading the actual row id after an `insert_conflict(update:)` upsert on SQLite.
- `Dataset#multi_insert(hashes, slice: nil)` and `Dataset#import(columns, values, slice: nil)`: multi-row inserts split automatically at the dialect bind limit inside one transaction, with `insert_conflict` and `returning` support.
- Savepoint-aware `Database#after_commit` and `Database#after_rollback`: hooks registered inside a rolled-back savepoint never fire `after_commit`; hooks inside a released savepoint promote to the parent transaction.
- Keyset pagination via `Dataset#paged_each(rows_per_fetch: 1000)` and `ModelDataset#paged_each` (with per-batch `eager` loading), paging by `ORDER BY` keys rather than `OFFSET`. The order must end in a unique column; models add their primary key themselves.
- Dataset additions: `Dataset#union(other, all: false)`, `Dataset#exists`, `Dataset#avg`, `Dataset#last(count = nil)`, `Dataset#with`, `Dataset#with_recursive`, and window functions via `Spinoff.over` / `Identifier#over` and `Identifier#as`.
- Model additions (CRuby and native FFI): `many_to_many` with single-query `eager` loading, `optimistic_locking` (`lock_version` and `Spinoff::StaleObject`), Spinel-compilable `enum` declarations (`enum_values`, `enum_value`, `where_enum`, `enum?`), and `ModelDataset#avg`/`#last`/`#paged_each`.
- Schema dump (`Spinoff::Schema.dump(db)` and `Spinoff::Schema.dump_sql(db)`) and optional reversible `down:` migrations (`Spinoff.migration(N, down: ->(s) { ... })` + `Migrator.run(..., target: lower)`).
- Brand logo, icon, banner, and social card assets under `docs/assets/`, plus the Spinoff logo and banner in `README.md`.

## [0.8.5.pre3] - 2026-12-15

### Added

- `Spinoff::ModelEmitter` (`require "spinoff/model_emitter"`, CRuby only): writes literal `Spinoff::Model` columns from a migrated SQLite table (`emit`), keeping custom code in the model file, and reports schema drift read-only (`check_models`, `check_files`). Used by `road generate model` and `road db check`. See `docs/models.md`.

## [0.8.5.pre2] - 2026-12-15

### Added

- Opt-in PostgreSQL support (`require "spinoff/postgres"`): standalone `Spinoff::Postgres` driver over `libpq` through Spinel FFI (with `blocking: true` on network calls) and the `pg` gem on CRuby, `Spinoff.postgres(conninfo, readonly: false)` sharing datasets, `Spinoff::Model`, transactions, schema DDL and advisory-locked migrations, `Spinoff::Error` base class with `PostgresError`, `SerializationFailure` and `ConnectionLost`, automatic reconnect on mid-query or idle server disconnects, and automatic cache invalidation on DDL and `search_path` changes. SQLite-only builds do not load or link `libpq`.

## [0.8.5.pre1] - 2026-12-15

First package for RubyGems, as an experimental prerelease. The code is 0.8.4's.

### Changed

- The gem names its source and changelog, and requires two-factor sign-in to publish.

## [0.8.4] - 2026-12-15

### Added

- Optional per-database instrumentation hooks (`db.observer = sink`, `db.observer`, `db.observer_errors`) matching the profiling contract v1 with no dependency on `spin-profiler` or `road`. Tracks single logical queries across prepare/cache (`hit`, `miss`, `temporary` reentrant lease, `unknown` for direct `run`), bind, step and reset using bounded opaque integer statement IDs, separates streaming row-callback time via `phase("row")`, traces transactions and savepoints with depth and outcomes without counting transaction control SQL as queries, isolates observer errors and recursion, and skips all profiling work when `observer` is `nil`. Checked by `test/observer_test.rb` and `probe/observer.rb` on CRuby, native FFI and bundled SQLite (docs/contract.md, "Instrumentation").

- `db.fetch_all(sql, binds = [])`: every row of a raw query, in order, as the Array of Hashes `each_row` yields one by one; `[]` when there are none. Values bind as in `each_row`, never into the SQL. It holds the whole result in memory, so `each_row` stays the way to stream a large one, and a dataset's `.all` the way when the query fits a dataset. It replaces the `rows = []; db.each_row(...) { |r| rows << r }` pattern (Workshop Desk has three). Named `fetch_all`, not `fetch`, because Sequel's `DB.fetch` returns a chainable dataset and this returns rows.

### Fixed

- A transaction left by `break`, `return` or `throw` whose COMMIT fails (`DatabaseBusy` while a reader holds the rollback journal, a full disk) is now rolled back and the error raised, as after a normal end. Before, the transaction stayed open and every later `transaction` on that `Database` failed with "cannot start a transaction within a transaction". docs/contract.md, "Transactions", now lists every exit (end, `next`, `break`, `return`, an Exception such as a Road halt, `rollback: true`, failed BEGIN, failed COMMIT), savepoints, `immediate:`, retries, ownership and bind rules; `probe/transactions.rb` checks them on CRuby and both native drivers, with nulls, BLOBs, timestamps, foreign keys and migration history.

- A query run from another query's row callback with the same SQL text no longer resets the outer cursor. Before, `each_row`, `each_values` and Dataset#each started the outer loop over (ids 1, 1, 2), and a lookup repeated on every row never finished. The cached statement now stays leased to the running query, and a nested one gets a temporary statement that is finalized when it exits, also after `break`, a raised error or a failed bind. `probe/nested_reads.rb` checks it natively with both drivers (docs/concurrency.md, "Cursors").
- `Database#close` from inside a query's row callback raises `SQLiteError` ("close called while a query is running") instead of finalizing the running statement under it, which crashed the native binary.
- The native driver raises `SQLiteError` for a bind SQLite refuses, such as more values than `?` placeholders. Before, it ran the statement without them, while the sqlite3 gem raised its own `SQLite3::RangeException`, which now also arrives as `Spinoff::SQLiteError`.

### Changed

- Versions: main's `Spinoff::VERSION` is now `0.8.4.dev`, and `bin/package` builds the committed HEAD as `0.8.4.dev.N.gSHA` (N counts the commits), with the same bytes for the same commit. A release version is built only from its tag. Before this, main said 0.8.3 while differing from the v0.8.3 tag. Road's supported range (`>= 0.8.3, < 0.9`) takes releases only; name a `.dev` package's exact version to try it.

### Added

- `lib/spin-off.rb`, which loads `spinoff`. A bare `gem "spin-off"` now loads Spinoff through `Bundler.require`. Before, Bundler looked for `spin-off` and `spin/off`, found neither and loaded nothing, so `Spinoff.sqlite` was undefined unless the Gemfile said `require: "spinoff"`. That option still works. `require "spinoff"` stays the library's name in code and in Spinel builds.

- docs/contract.md: the proposed 1.x contract. It covers stability levels, the API by
  runtime, the exact bundled-SQLite subset (datasets, statements, transactions and
  migrations; no models or date and time columns, which Spinel 2cee0d0120 refuses through
  its date package), the gates and reporting.
- CI: Ruby 4.0 joins 3.3 and 3.4. A native job runs `bin/probe` and
  `bin/probe --bundled-sqlite` on macOS arm64 and Linux amd64 against Road's pinned
  Spinel.

### Changed

- Native CI verifies the pinned compiler, rejects empty reference output and saves
  parity results and compiler logs without uploading databases or executables.

- `bin/probe` writes to build/ffi, and `bin/probe --bundled-sqlite` to build/bundled.
  Before, the two modes shared build/ and the second run overwrote the first one's
  outputs and binaries.

### Fixed

- Two processes running the same migrations at once no longer apply one twice. Each migration now runs in an immediate transaction that reads `schema_info` again, so the second process waits and then skips what the first committed; `schema_info` is created the same way. Before, one of them failed on the duplicate change (a column that already exists), and in 2 of 10 rehearsed races the database was left at an older version than a runner reported.

### Added

- docs/migrations.md lists the operations on an existing table (`add_index` among them), what a unique index does with NULL, rescuing `UniqueConstraintViolation`, and `Migrator.run(target:)` for testing an upgrade. Road's starter exercise found these missing.
- A rehearsed restore drill: `docs/recovery.md` (the write freeze, a failed upgrade, restoring the `backup:` copy, and when expand/contract allows a binary rollback), `test/recovery_test.rb`, and `probe/recovery.rb` in both `bin/probe` modes. The drill starts from a database Sequel migrated and filled (`test/fixtures/sequel_fixture.rb`, dumped to `probe/fixtures/sequel_app.rb`). Sequel is a test-only gem.

## [0.8.3] - 2026-12-12

### Fixed

- `Database#write` and `#single_value` reset their statement when it raises, as `each_row` and `each_values` already did. On the native driver a write refused with "database is locked" kept its statement active, and after a refused `BEGIN IMMEDIATE` the connection stayed locked out of writing and read an old snapshot even once the other writer had committed. The sqlite3 gem driver was not affected. A new probe, `busy_reset`, runs in both `bin/probe` modes.

## [0.8.2] - 2026-12-12

### Fixed

- A native build of a program that loads `uri` (directly or through `net/http`) together with Spinoff no longer fails with refusals from the sqlite3 gem driver. Spinel stopped deciding the driver switch at build time when it was one `&&` condition in such a program; the two conditions are now nested, and the sqlite3 gem driver lives in `lib/spinoff/sqlite_gem.rb`. A new probe, `with_uri`, builds in both `bin/probe` modes.

## [0.8.1] - 2026-12-12

### Fixed

- `Spinoff.sqlite` applies `busy_timeout:` before its other options. Processes opening one WAL database at the same moment, for example a worker pool starting, could fail at once with "database is locked" while setting `journal_mode:`, despite the timeout they asked for.

## [0.8.0] - 2026-12-12

### Added

- `Spinoff.sqlite` takes `journal_mode:`, `synchronous:`, `foreign_keys:` and `busy_timeout:`. Each is applied on open and read back. Invalid values raise `ArgumentError` before the file is opened, and a value SQLite refuses raises `SQLiteError` after closing the connection. Without them nothing changes. docs/connections.md has the recipe and a per-connection inventory checked on CRuby, native FFI and the bundled adapter.
- `Spinoff::DatabaseBusy`, a `SQLiteError` subclass, for SQLite’s "database is locked": a lock held past the busy timeout, a stale WAL snapshot that cannot become a writer, or a COMMIT blocked by a reader. Code rescuing `SQLiteError` is unaffected.
- docs/concurrency.md: connection ownership, busy timeouts and safe retry boundaries, checked by a cross-process contention probe on CRuby, native FFI and the bundled adapter.

## [0.7.0] - 2026-12-12

### Added

- Spinel builds can select its bundled `sqlite3` package with `-D SPINOFF_BUNDLED_SQLITE`.
  It shares CRuby's adapter for datasets and migrations. Native builds that use
  `Spinoff::Model` continue to use the default FFI adapter.

## [0.6.0] - 2026-12-12

### Added

- Typed date columns and SQLite BLOB values for native apps.

## [0.5.0] - 2026-12-11

What a dictionary app needed to move off Sequel.

### Added

- `Spinoff::Model` (`require "spinoff/model"`): typed columns, defaults, validation, hooks,
  `many_to_one`, `one_to_many` and `one_to_one` with eager loading, composite keys, timestamps,
  and `Model.problems` to compare the classes with the database. See docs/models.md.
- Conditions: `Spinoff.or`, `Spinoff.like`, `Spinoff.escape_like`, and literals in `where`,
  `exclude` and `order`, binds included.
- `distinct`, `select_rows`, `select_hash`, `select_hash_groups`, `any?`, `none?` and
  `Database#table_exists?`.
- Migrations: `set_column_allow_null`, `set_column_not_null` (the table is rebuilt with its rows,
  indexes and triggers), `add_foreign_key`, `t.check`, and `key:` on `t.foreign_key`.

### Changed

- The migrator turns `foreign_keys` off while it runs and checks every reference before each
  migration commits, as SQLite advises for rebuilding a table. A delete in a migration no longer
  cascades; one that leaves a broken reference is undone and raises.

### Fixed

- `select_map` of a qualified column (`Spinoff.qualify(:notes, :term)`) returned nils.

## [0.4.0] - 2026-12-10

- One file per migration, as in Sequel: `Spinoff.migration(1) { |schema| ... }` in
  `db/migrations/001_name.rb`, run as `Migrator.run(db, Spinoff.migrations)`.
  `Migrator.missing(directory)` lists files an app's index does not require.

## [0.3.0] - 2026-12-10

What the shop app (mise) needed to move off Sequel.

### Fixed

- `transaction` rolls back on any exception, a Road `halt` included; it used to leave the
  transaction open, and every later one on the connection failed. `return` or `break` out of the
  block commits.
- A `Time` is stored as UTC `2026-12-10 10:00:00.500000`, the text Sequel writes in a UTC process,
  instead of `2026-12-10 12:00:00 +0200`, which neither sorts nor compares with existing rows.
- A row block that raises releases its statement, which otherwise held a stale snapshot.

### Added

- Nested `transaction` (a savepoint), `transaction(immediate: true)` for several processes writing
  one file, and `transaction(rollback: true)` for tests.
- `UniqueConstraintViolation`, `ForeignKeyConstraintViolation`, `NotNullConstraintViolation` and
  `CheckConstraintViolation`, all `SQLiteError`s.
- `Spinoff.time(text)` and `Spinoff.timestamp(time)`; `t.datetime` columns.
- `where(id: dataset)` is `IN (SELECT ...)`; `first(slug: "a")`; `as_hash(:id)`, `to_hash_groups(:id)`.
- `Spinoff.sqlite(path, readonly: true)` and `Database#close`.

## [0.2.0] - 2026-12-09

- Published as the `spin-off` gem (`require "spinoff"` is unchanged).

- `where`/`exclude` with Ranges: `a..b` is BETWEEN, `a...b` is `>=` and `<`, open ends drop a bound.
- `reverse_order`, `map`, `select_map`.
- `Spinoff.lit(sql, *binds)` as a value in `insert` and `update`.
- Upserts: `insert_conflict` (DO NOTHING) and `insert_conflict(target:, update:, update_where:)`
  with `Spinoff.excluded(:col)`; `insert` returns nil when the conflict skipped the row.
- `max`, `min`, `sum`, `group`, `having`, `group_and_count` and `Spinoff.function(:count, :col)`.
- `join`, `left_join`, `Spinoff.qualify`, `Spinoff.all_columns`, `Spinoff.as`. `update` and
  `delete` refuse joined datasets.
- `Spinoff::Schema` (`create_table` with a `|t|` builder, `add_column`, `drop_column`,
  `rename_column`, `add_index`, `drop_index`, `rename_table`, `drop_table`), writing Sequel's SQLite DDL.
- `Migrator.run(..., backup: path)` copies the database with `VACUUM INTO` before the first pending
  migration and names the copy when a migration fails. Migrations only go up.
- `Spinoff::Migration` and `Spinoff::Migrator` (`run`, `current`, `ahead?`), compiled into the
  app and compatible with databases Sequel migrated.

## [0.1.0] - 2026-12-09

- Datasets: `where` (Hash with equality, `IN` and `IS NULL`; SQL fragment with binds),
  `exclude`, `select`, `order` with `Spinoff.desc`, `limit`, `offset`, `first`, `all`,
  `each`, `count`, `get`, `empty?`, `insert`, `update`, `delete`, `sql`.
- `Database#transaction`, `#run`, prepared statements cached per SQL text.
- `Spinoff::SQLite`: libsqlite3 through Spinel's FFI natively, the sqlite3 gem on CRuby.
- Verified with Spinel master `b0c011c47`.
