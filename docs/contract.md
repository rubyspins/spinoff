# The 1.x contract (proposed)

This page lists what spin-off promises from 1.0 on, and the check behind each promise.
Until 1.0 it is a proposal: 0.x minor releases may still break the API, and the
CHANGELOG names every break.

## Levels

- **Stable:** frozen for every 1.x release. Removal requires a new major version and at least one minor
  release with a deprecation notice: a CHANGELOG Deprecated entry and a one-time warning on
  CRuby.
- **Experimental:** works and is tested, but a 1.x minor release may change it.
- **Private:** everything not listed here or in the guides, such as `SpinoffSQL`,
  `ConnectionSettings`, `ModelColumn`, `Association` and `Identifier`, and the FFI
  functions.

## Runtimes

| Runtime | Driver | How it is selected | Checked by |
|---|---|---|---|
| CRuby 3.4, 4.0, 4.1 | the sqlite3 gem (>= 2.0) | default | `rake test`, workflow `test` |
| Native, FFI | system libsqlite3 | default Spinel build | `bin/probe` (build/ffi) |
| Native, bundled | Spinel's bundled sqlite3 package | `spinel -D SPINOFF_BUNDLED_SQLITE` | `bin/probe --bundled-sqlite` (build/bundled) |

Spinoff CI uses rubyspins/spinel [`edge`](https://github.com/rubyspins/spinel/tree/edge) for these checks.

### The bundled subset (exact)

Checked on macOS arm64 against rubyspins/spinel `7783a8c658` on 2026-12-25. Every bundled build
reports one refusal deferred to run time, in Spinel's own `packages/sqlite3/sqlite3/database.rb`
(`define_method` with a non-literal block), which the probes do not reach.

| Probe | What it uses | Bundled |
|---|---|---|
| probe | `Database`, datasets (where, order, limit, joins, aggregates, insert, update, delete, conflicts), transactions, BLOB, raw statements | ✓ 91 lines match |
| contention | `DatabaseBusy`, busy timeout, retry, cursors | ✓ 55 |
| connections | connection settings, per-process connections | ✓ 27 |
| with_uri | `file:` URIs | ✓ 3 |
| busy_reset | a connection that can write again after `database is locked` | ✓ 6 |
| recovery | migrations (add_column, run, set_column_not_null, create_table), restore drill, two migrators racing | ✓ 31 |
| nested_reads | a query run from another one's row callback, bind and close errors | ✓ 14 |
| transactions | every transaction exit, failed BEGIN and COMMIT, savepoints, nulls, BLOB, timestamps, foreign keys, migration history, binds | ✓ 35 |
| observer | optional `Database#observer`: queries, statement cache/leases, row callback isolation, transactions, errors, redaction | ✓ 26 |
| returning | `Dataset#returning` on `insert`, `insert_conflict`, `update` and `delete`, block streaming, binds and rollback | ✓ 27 |
| queries | `multi_insert`/`import`, `after_commit`/`after_rollback`, `paged_each`, `page`/`after`, `union`/`exists`/`avg`/`last`, CTEs (`with`/`with_recursive`), window `over`, direction-hash `order`, `where.not`, `pluck`/`pick`, and `ARG` ranges | ✓ 55 |
| sql_alias | `require "spinoff/sql"`: expressions through `SQL` | ✓ 8 |
| schema_dump | `Schema.dump` / `Schema.dump_sql` round-trip, collations and reversible `down` migrations | ✓ 11 |
| statement_cache | `statement_cache_size` cap, least recently used eviction, leased statements kept | ✓ 13 |
| models | `Spinoff::Model` (columns, associations, hooks, validation helpers) | ✓ 31 |
| model_queries | `many_to_many` with eager loading, optimistic locking, enums, `avg`/`last`/`paged_each`/`page`/`after`, ActiveRecord-style `joins`/`WhereChain`/finders/`ModelQuery`, commit hooks, `validate`-all, `dependent: :destroy`, and quiet-answer guards | ✓ 20 |
| data_version | `Spinoff::DataVersion`, across connections and a forked process | ✓ 4 |
| read_cache | `Spinoff::ReadCache`: what is kept, commits, pinning, threads and a forked process | ✓ 10 |
| date_columns | `:date` and `:datetime` columns, `Date`, through a model | ✓ 1 |

Models and date columns need that revision or later: earlier compilers refuse them, or stop with
an internal error. The probes for threads, shared writers, the file write lock and checkpoints run
under the FFI driver only.

Declaring a SQL column and reading its raw value through a dataset does not imply automatic
conversion to a Ruby Date or Time.

## API

### Connection and statements (`spinoff/sqlite`): stable on all three runtimes

Road aliases this surface as `Road::SQLite` and `Road::SQLiteError`.

| API | Notes |
|---|---|
| `SQLite.new(path, readonly: false)`, `exec`, `prepare`, `last_insert_id`, `changes`, `close` | `changes` is the affected rows of the last statement |
| Statement: `reset`, `bind_int`, `bind_float`, `bind_text`, `bind_blob`, `bind_null`, `step`, `int`, `float`, `text`, `blob`, `column_count`, `column_name`, `column_type`, `close` | `column_type` is `SQLite::INTEGER`, `FLOAT`, `TEXT`, `BLOB` or `NULL` |
| `SQLiteError`, `DatabaseBusy`, `ConstraintViolation` and its subclasses `UniqueConstraintViolation`, `ForeignKeyConstraintViolation`, `NotNullConstraintViolation`, `CheckConstraintViolation` | SQLiteError.for matches SQLite message prefixes. Unrecognized messages produce the base SQLiteError |

### Datasets (`spinoff`): stable on all three runtimes

| API | Notes |
|---|---|
| `Spinoff.sqlite(path)`, `db[:table]`, `db.run`, `db.table_exists?`, `db.single_value(sql, binds)`, `db.each_row(sql, binds)`, `db.fetch_all(sql, binds = [])`, `db.close` | Connection options include `readonly:`, `foreign_keys:`, `busy_timeout:` (ms), `journal_mode:`, `synchronous:`, `cache_size:`, `mmap_size:`, `temp_store:` and `locking_mode:` |
| `db.transaction(immediate: false, rollback: false)`, `db.after_commit`, `db.after_rollback` | See [Transactions](#transactions-stable-on-all-three-runtimes): every exit path, failed BEGIN and COMMIT, savepoints, and savepoint-aware commit/rollback hooks |
| `where`, `where.not`, `exclude`, `order` (including `{col: :desc}`), `reorder`, `reverse_order`, `limit`, `offset`, `select`, `distinct`, `group`, `having`, `join`, `left_join`, `union`, `with`, `with_recursive` | |
| `all`, `to_a`, `each`, `paged_each`, `page`, `after`, `first`, `last`, `get`, `select_map`, `select_rows`, `pluck`, `pick`, `select_hash`, `select_hash_groups`, `to_hash_groups`, `as_hash`, `map`, `count`, `sum`, `avg`, `min`, `max`, `group_and_count`, `empty?`, `any?`, `none?`, `exists` | Rows are `Hash[String, value]`. Values are Integer, Float, String, a binary String for BLOB, or nil. `paged_each` pages by key, never `OFFSET`, and needs an order that ends in a unique column, as `page` and `after` do. `page` returns a `Spinoff::Page` (`rows`, `number`, `per`, `next_page`, `previous_page`, `empty?`, `total`, `last_page`) |
| `insert`, `multi_insert`, `import`, `insert_conflict`, `update`, `delete`, `returning` | Updates and deletes return affected row counts. Insert returns the connection’s last inserted rowid or nil when skipped. `multi_insert`/`import` split at the dialect bind limit inside one transaction. Chain `returning` (`RETURNING *` or named columns/identifiers, SQLite 3.35+ or PostgreSQL) to return affected row Hashes directly (or stream them with a block, returning `nil`) |
| `Spinoff.blob(bytes)` | Binds as BLOB. A plain String binds as TEXT |
| `Spinoff.lit`, `as`, `asc`, `desc`, `like`, `escape_like`, `function`, `over`, `or`, `qualify`, `excluded` | |
| `Spinoff[:column]` with `+ - * / > >= < <= & \|`, `Spinoff.case(conditions, default)` | Values and conditions for `where`, `exclude`, `update`, `insert` and `order`, not columns for `select` |
| `SQL` (`require "spinoff/sql"`) | The same module as `Spinoff`, under a shorter name |
| `Dataset#as(name)`, `Dataset#json_query(root)` with `all` and `first` | A subquery as a value for `select`; JSON text the database writes |
| `Spinoff.function(:count).filter(conditions)` | `FILTER (WHERE …)`, for `having`, which takes conditions as `where` does |
| `Spinoff.cast(value, type)` | `CAST(value AS type)`, the type as the database spells it. Of a column it also works in `select`; a String is a value |
| `Spinoff::ARG`, `Spinoff::LIST` | Values a [query](queries.md) is given when it runs. `LIST` takes an Array |
| `db.user_version`, `db.user_version=`, `db.without_foreign_keys { }`, `db.foreign_key_violations` | SQLite only: `ArgumentError` on PostgreSQL |
| `db.data_version`, `Spinoff::DataVersion` (`require "spinoff/data_version"`) | An Integer that changes when another connection commits; the class keeps a connection for it per process |
| `Spinoff::ReadCache` (`require "spinoff/read_cache"`) | `fetch(key) { … }`, `pinned { … }` and `version`: values kept in the process until anyone commits |
| `Spinoff.ilike(column, pattern)`, `Spinoff.json_at(column, *path)`, `Spinoff.json(value)` | Any-case `like`; a value inside a JSON column, which is text on PostgreSQL and keeps its type on SQLite; a value that binds as JSON |

### Transactions: stable on all three runtimes

`db.transaction(immediate: false, rollback: false) { ... }` returns the block's value. How
the block is left decides what is kept. [probe/transactions.rb](../probe/transactions.rb)
reads the result from a second connection after each exit, on CRuby and both native
drivers; [test/transaction_exits_test.rb](../test/transaction_exits_test.rb) has the same cases.

| The block | Outer transaction | Nested (a savepoint) | Raised to the caller |
|---|---|---|---|
| ends, or `next value` | COMMIT | RELEASE: kept if the outer one commits | — |
| `break value`, `return` (and `throw`, checked on CRuby only: the native probes do not use catch/throw) | COMMIT, as an end | RELEASE | — |
| raises any Exception (a `StandardError`, or a Road `halt`, which is not one) | ROLLBACK | ROLLBACK TO: only its own writes are undone | the same exception |
| any of the above with `rollback: true` | ROLLBACK | ROLLBACK TO | the block's exception, if any |

- **Failed BEGIN** (`DatabaseBusy` from `BEGIN IMMEDIATE`, or any error): the block does
  not run, nothing is open afterwards, and the error is raised.
- **Failed COMMIT** (`DatabaseBusy` when a reader holds the rollback journal, a full disk):
  the transaction is rolled back, so none of the block's writes persist, and the COMMIT's
  error is raised. This holds after `break` and `return` too. If SQLite already rolled back,
  the first error is the one raised.
- **Depth**: after any exit, the next `transaction` on the same `Database` starts a fresh
  outer transaction (or a savepoint one level up, inside an open one).
- **immediate: true** takes the write lock at BEGIN, so a block that reads and then writes
  waits for the busy timeout there, instead of failing on a stale snapshot later. Inside
  an open transaction it is a savepoint like any other.
- **Retrying** is the app's: Spinoff never runs a block twice. Retry the whole block on
  `DatabaseBusy` ([concurrency.md](concurrency.md)). Side effects outside the database
  (mail, HTTP) are not undone by a rollback.
- **Ownership**: one `Database` belongs to one thread at a time and to the process that
  opened it ([connections.md](connections.md)). The depth and the statement cache are
  per `Database`, not per thread. The cache keeps at most `statement_cache_size` statements
  (256 by default), least recently used first ([connections.md](connections.md#statement-cache)).

**Binds** (every query): values bind by position. A value left out is NULL, never the
value of an earlier run of the same statement (both drivers clear bindings on reset). More
values than `?` placeholders raise `SQLiteError` ("column index out of range") on all
three runtimes. nil, true and false bind as NULL, 1 and 0; a Time as its UTC text
(`Spinoff.timestamp`); `Spinoff.blob(bytes)` as a BLOB; anything else as text.

### Migrations (`spinoff/migration`, `spinoff/schema`): stable on all three runtimes

- Files `db/migrations/NNN_name.rb` with `Spinoff.migration(N) do |schema| ... end`, and a
  literal `require_relative` index.
- `Migrator.run(db, migrations, target: nil, backup: nil)` advances `schema_info.version`
  (or steps down when every reverted migration supplies `down:`). Use `Migrator.current` to
  inspect it, `Migrator.missing` to check the file index, and `Schema.dump(db)` /
  `Schema.dump_sql(db)` to dump the live schema. `dump`, and `dump_sql` on PostgreSQL, leave
  out CHECKs, composite foreign keys, string lengths and defaults on foreign key columns; a collation you made on
  PostgreSQL has to exist first. Each migration commits independently.
  See [the recovery drill](recovery.md) before restoring a pre-upgrade backup.
- Each migration runs in an immediate transaction, so two migrators never apply one
  twice.
- Operations: `create_table`, `add_column`, `set_column_not_null`, `add_index`, `run`,
  and `table.date`.

### Models (`spinoff/model`): stable on all three runtimes (bundled needs rubyspins/spinel `edge`)

- `column` with the types `:integer`, `:string`, `:text`, `:boolean`, `:float`, `:date`,
  `:datetime` and `:json`; `timestamps`; `enum`; `optimistic_locking` (`Spinoff::StaleObject`);
  associations (`many_to_one`/`belongs_to`, `one_to_many`/`has_many`, `one_to_one`/`has_one`,
  with `dependent: :destroy` on `has_many`/`has_one`/`one_to_many`/`one_to_one`,
  `many_to_many` with `eager`/`includes`/`preload`); `ModelDataset` (`joins`, `left_joins`,
  `distinct`, `where.not`/`associated`/`missing`, `find`, `find_by`, `find_by!`, `sole`,
  `find_sole_by`, `exists?`, `pluck`, `pick`, `ids`, `excluding`, `paged_each`, `find_each`, `page`, `after`,
  `avg`, `last`, `where_enum`, `query`); `ModelQuery` (`Model.from...query`); `validate` with
  validation helpers (`validates_presence`, `validates_length`, `validates_format`,
  `validates_inclusion`, `validates_numericality`, `validates_uniqueness`, `validates_confirmation`);
  `errors`.
- `save` raises `ValidationFailed`; `try_save` answers `false` instead. A database constraint
  error passes through unchanged, for example `UniqueConstraintViolation`.
- Hooks: `before_validation`, `before_create`, `before_save`, `after_create`,
  `after_update`, `after_save`, `before_destroy`, `after_destroy`, inside the transaction;
  `after_create_commit`, `after_update_commit`, `after_destroy_commit` and `after_commit` after the
  outermost one commits.
- `Model.problems` lists columns missing from the database.

### Conversions for model attributes

- **`:date`:** reads as `Date` and is stored as an ISO 8601 calendar date.
- **`:datetime`:** reads as UTC `Time`. Spinoff writes Time values as `YYYY-MM-DD HH:MM:SS.ffffff` in UTC.
- **BLOB:** reads as a binary String.
- Checked by `probe/date_columns.rb` and `test/model_test.rb`, on CRuby and native FFI.

### Instrumentation (`Database#observer`): experimental on all three runtimes

Each `Database` holds one optional observer (`db.observer = sink`, default `nil`; `nil` detaches).
Spinoff has no dependency on `spin-profiler` or `spin-road`, calls plain methods only, and skips
all ID assignment, SQL classification and callbacks when `observer` is `nil`.

- **Callbacks**: `hello("spinoff", "query,transaction,rows,phase")`, `query_start(statement, operation, cache, source)`,
  `query_finish(rows, outcome)`, `phase_start("row")`, `phase_finish(outcome)`, `transaction_start(depth, source)`,
  `transaction_finish(outcome)`.
- **Redaction**: arguments are integers and allowlisted strings only — never SQL text, bind values,
  paths, exception messages or handles. `statement` is a bounded per-database integer ID (at most
  1024 distinct SQL texts; overflow emits `0`). `source` is `""`.
- **Queries**: one logical span across prepare/cache, bind, step and reset. `cache` is `"hit"`,
  `"miss"`, `"temporary"` (reentrant lease while an outer cursor holds the same SQL) or `"unknown"`
  (direct `db.run`, including multi-statement batches, which count as one query with `rows: -1`).
  Materializing reads (`all`, `first`, `fetch_all`, `select_map`, `Model.all`) emit only query events;
  streaming row callbacks (`each_row`, `each_values`, `Dataset#each`, `Dataset#map`) bracket `yield`
  with `phase("row")` so callback time separates from SQL time.
- **Transactions**: `BEGIN`, `SAVEPOINT`, `COMMIT`, `RELEASE` and `ROLLBACK` emit only
  `transaction_start(depth, "")` / `transaction_finish(outcome)` (`"ok"`, `"rollback"` or `"error"`
  for failed `BEGIN`/`COMMIT`), never query events.
- **Isolation**: each span finishes on the observer that saw its start. `StandardError` raised by
  an observer is rescued and counted in `db.observer_errors`; callbacks made while an observer is
  running on the same `Database` do not re-enter it. `DatabaseBusy` currently maps to `"error"`
  (elapsed query time is total wall time, not measured lock wait).
- Checked by `test/observer_test.rb` and `probe/observer.rb` on CRuby, native FFI and bundled SQLite.

### PostgreSQL (`spinoff/postgres`): experimental on CRuby and native FFI

Opt-in via `require "spinoff/postgres"`. SQLite-only builds never load `spinoff/postgres`,
never link `libpq`, and do not change binary size. CRuby wraps the `pg` gem; Spinel native
builds call `libpq` through FFI with `blocking: true` on network calls so other threads can run.

- **API**: `Spinoff::Postgres.new(conninfo)` (`exec`, `exec_params`, `prepare`, `changes`,
  `bad?`, `reset!`, `close`) and `Spinoff.postgres(conninfo, readonly: false)` returning a
  `Spinoff::Database` sharing datasets, transactions, schema DDL and migrations.
- **Errors**: `Spinoff::Error` is the common base of `SQLiteError` and `PostgresError`.
  PostgreSQL maps `23505`/`23503`/`23502`/`23514` to Spinoff's `ConstraintViolation` subclasses,
  `40001`/`40P01` to `SerializationFailure`, and connection/shutdown failures (`08000`–`08007`,
  `57P01`–`57P03`, `CONNECTION_BAD`) to `ConnectionLost`, `55P03` (lock timeout) to `DatabaseBusy`,
  and `0A000` to `FeatureNotSupported`. Constraint errors and `DatabaseBusy` are not
  `PostgresError`s: rescue `Spinoff::Error` to catch everything.
- **Exceptions vs SQLite**:
  - **Placeholders**: `?` placeholders are translated to `$1, $2, ...` outside quotes and comments.
    For the `?` operators of `jsonb`, call the functions: `jsonb_exists(data, ?)`.
  - **`Spinoff.case`**: PostgreSQL reads a `CASE` whose branches are all bound values as text. Give one
    branch a type: `Spinoff.cast(1, :integer)`.
  - **Integers**: `integer` columns and primary keys in migrations are `bigint`, 64-bit as in SQLite.
  - **`numeric`**: a whole number that fits 64 bits reads as Integer, any other as Float, which can
    lose digits. Keep money in integer cents, or select `Spinoff.cast(:price, :text).as(:price)`.
  - **Times**: the session is UTF-8 and UTC, so a `timestamptz` reads as UTC, with `+00` at the end. Times read
    with all six digits of the fraction, as `Spinoff.timestamp` writes them.
  - **Booleans**: bind and read as Ruby `true`/`false` (not `1`/`0`).
  - **NUL bytes**: PostgreSQL text rejects `\0` (`PostgresError`); use `Spinoff.blob` (`bytea`) for binary data.
  - **`insert` return value**: uses `RETURNING <pk>` for tables with a single-column primary key
    and returns `nil` on PK-less or composite-PK tables (and when `ON CONFLICT DO NOTHING` skips
    a row; note PostgreSQL identity sequences still advance on skipped inserts).
  - **Transactions**: `immediate: true` runs `BEGIN`; `isolation:` accepts `:read_committed`,
    `:repeatable_read` or `:serializable`. Spinoff never retries a transaction silently.
    An error aborts the whole transaction, even when rescued, and the block then raises instead of
    pretending to commit. To rescue an error and go on, put that statement in a nested `transaction`.
  - **Reconnect**: killing the server mid-query raises `ConnectionLost`; the next top-level query
    or transaction reconnects automatically and rebuilds cached statements. Idle sockets closed
    between requests are detected via non-blocking `poll`/`select` before the next top-level
    query and reconnected transparently. A reconnect loses your own `SET`s: put them in the
    connection URI or on the role. After `close`, queries raise.
  - **Processes**: open the database after forking. A connection must not be shared by processes.
  - **DDL and `search_path`**: DDL (`CREATE`, `DROP`, `ALTER`) and `SET search_path` invalidate
    cached prepared statements and primary-key metadata automatically. When another
    connection changes a table, the next `SELECT *` prepares itself again; inside a transaction it
    raises `FeatureNotSupported` once, because PostgreSQL has aborted the transaction.
  - **Migrations**: use PostgreSQL transactional DDL and a session advisory lock so concurrent
    deploys do not migrate at once. `backup:` raises `MigrationError` — backups are the operator's job.
  - **Models**: `Spinoff::Model` (typed columns including `:boolean`, `:date`, `:datetime`, `:json`,
    associations, hooks, and `Model.problems`) works on PostgreSQL on CRuby and native FFI.
  - **Only on PostgreSQL**: array columns, `contains`, `listen` and `notify` raise on SQLite, and row
    and advisory locks change nothing there. See [postgres.md](postgres.md).
  - **Out of scope for now**: cross-process connection pooling.
- Checked by `test/postgres_*_test.rb` and `bin/probe --postgres` on PostgreSQL 16+ (workflow `postgres`).

## Gates

| Gate | Command | Where |
|---|---|---|
| CRuby | `bundle exec rake test` and `ruby probe/probe.rb` | 3.4 and 4.1 on every PR, 4.0 weekly |
| Native FFI | `bin/probe` | macOS arm64, Linux amd64 |
| Native bundled | `bin/probe --bundled-sqlite` | macOS arm64, Linux amd64 |
| PostgreSQL | `SPINOFF_PG_URL=... bundle exec rake test` and `bin/probe --postgres` | PostgreSQL 16+, CRuby and native FFI |

The gates fail if tests or compilation fail, a probe exits unsuccessfully, the CRuby
reference is empty or the native output differs. Deferred compiler refusals appear
in the logs. Passing parity covers only the paths each probe exercises.

CI divides each SQLite mode across two runners per OS, and runs the bundled one only on
`main`: run it locally when a change touches that driver. Set `SPINOFF_SHARD=1/2` to run the
first group locally. Without it, `bin/probe` runs every probe for the selected mode.
Each mode writes to its own directory, build/ffi or build/bundled, so a CI run can keep
both sets of outputs and compiler logs as artifacts. On Linux it compiles
the FFI probes with GCC and the bundled ones with Clang (`SPINOFF_CC=clang`), which is faster.

## Reporting

Report a bug on the repository's issue tracker. Include the probe or test that shows
it, both outputs, and `spinel --version`.

Report security problems privately to a maintainer, not in a public issue. GitHub
private vulnerability reporting should be turned on before 1.0.

Never attach a database that holds real data.
