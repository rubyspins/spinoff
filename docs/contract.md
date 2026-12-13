# The 1.x contract (proposed)

This page lists what spin-off promises from 1.0 on, and the check behind each promise.
Until 1.0 it is a proposal: 0.x minor releases may still break the API, and the
CHANGELOG names every break.

## Levels

- **Stable:** frozen for every 1.x release. Removing a stable API takes at least one minor
  release as deprecated first: a CHANGELOG Deprecated entry and a one-time warning on
  CRuby.
- **Experimental:** works and is tested, but a 1.x minor release may change it.
- **Private:** everything not listed here or in the guides, such as `SpinoffSQL`,
  `ConnectionSettings`, `ModelColumn`, `Association` and `Identifier`, and the FFI
  functions.

## Runtimes

| Runtime | Driver | How it is selected | Checked by |
|---|---|---|---|
| CRuby 3.3, 3.4, 4.0 | the sqlite3 gem (>= 2.0) | default | `rake test`, workflow `test` |
| Native, FFI | system libsqlite3 | default Spinel build | `bin/probe` (build/ffi) |
| Native, bundled | Spinel's bundled sqlite3 package | `spinel -D SPINOFF_BUNDLED_SQLITE` | `bin/probe --bundled-sqlite` (build/bundled) |

The Spinel revision is the one Road pins: `Road::SPINEL`, 2cee0d0120 for this proposal.

### The bundled subset (exact)

Checked on macOS arm64 against Spinel 2cee0d0120 on 2026-12-13. Every bundled build
reports two refusals deferred to run time. Both are in Spinel's own
`packages/sqlite3/sqlite3/database.rb:477,481` (`define_method` with a non-literal
block), and no spin-off path reaches them.

| Probe | What it uses | Bundled |
|---|---|---|
| probe | `Database`, datasets (where, order, limit, joins, aggregates, insert, update, delete, conflicts), transactions, BLOB, raw statements | ✓ 86 lines match |
| contention | `DatabaseBusy`, busy timeout, retry, cursors | ✓ 55 |
| connections | connection settings, per-process connections | ✓ 23 |
| with_uri | `file:` URIs | ✓ 3 |
| busy_reset | a connection that can write again after `database is locked` | ✓ 6 |
| recovery | migrations (add_column, run, set_column_not_null, create_table), restore drill, two migrators racing | ✓ 31 |
| models | `Spinoff::Model` | ✗ refused, 10 refusals, nothing written |
| date_columns | `:date` and `:datetime` columns, `Date` | ✗ refused, 7 refusals, nothing written |

The refusals in models and date_columns come from Spinel's date package
(`packages/date/date/time.rb:8,16,25`, conditional defs), which the bundled sqlite3
package loads together with `Date`. Under the FFI driver both probes pass.

**So the bundled driver supports datasets, raw statements, transactions and migrations.
It does not support models or date and time columns.** Native apps that use
`Spinoff::Model` or `:date`/`:datetime` must use the default FFI driver. The README says
the same.

## API

### Connection and statements (`spinoff/sqlite`): stable on all three runtimes

Road aliases this surface as `Road::SQLite` and `Road::SQLiteError`.

| API | Notes |
|---|---|
| `SQLite.new(path)`, `exec`, `prepare`, `last_insert_id`, `changes`, `close` | `changes` is the affected rows of the last statement |
| Statement: `reset`, `bind_int`, `bind_float`, `bind_text`, `bind_blob`, `bind_null`, `step`, `int`, `float`, `text`, `blob`, `column_count`, `column_name`, `column_type`, `close` | `column_type` is `SQLite::INTEGER`, `FLOAT`, `TEXT`, `BLOB` or `NULL` |
| `SQLiteError`, `DatabaseBusy`, `ConstraintViolation` and its subclasses `UniqueConstraintViolation`, `ForeignKeyConstraintViolation`, `NotNullConstraintViolation`, `CheckConstraintViolation` | The class is chosen from SQLite's extended error code, the same way on every runtime |

### Datasets (`spinoff`): stable on all three runtimes

| API | Notes |
|---|---|
| `Spinoff.sqlite(path)` / `Database`, `db[:table]`, `transaction`, `run`, `table_exists?` | |
| `where`, `exclude`, `order`, `reverse_order`, `limit`, `offset`, `select`, `distinct`, `group`, `having`, `join`, `left_join` | |
| `all`, `each`, `first`, `last`, `get`, `single_value`, `select_map`, `select_hash`, `select_hash_groups`, `to_hash_groups`, `as_hash`, `map`, `count`, `sum`, `min`, `max`, `group_and_count`, `empty?`, `any?`, `none?` | Rows are `Hash[String, value]`. Values are Integer, Float, String, a binary String for BLOB, or nil |
| `insert` (returns the id), `update` and `delete` (return the affected rows), `insert_conflict` | |
| `Spinoff.blob(bytes)` | Binds as BLOB. A plain String binds as TEXT |
| `Spinoff.lit`, `as`, `asc`, `desc`, `like`, `escape_like`, `function`, `or`, `qualify`, `excluded` | |

### Migrations (`spinoff/migration`, `spinoff/schema`): stable on all three runtimes

- Files `db/migrations/NNN_name.rb` with `Spinoff.migration(N) do |schema| ... end`, and a
  literal `require_relative` index.
- `Migrator.run`, `Migrator.missing`, and `schema_info`.
- Each migration runs in an immediate transaction, so two migrators never apply one
  twice.
- Operations: `create_table`, `add_column`, `set_column_not_null`, `add_index`, `run`,
  and `table.date`.

### Models (`spinoff/model`): stable on CRuby and native FFI only

- `column` with the types `:integer`, `:string`, `:boolean`, `:float`, `:date`,
  `:datetime` and `:json`; `timestamps`; associations; `validate`; `errors`.
- `save` raises `ValidationFailed`. A database constraint error passes through unchanged,
  for example `UniqueConstraintViolation`.
- Hooks: `before_validation`, `before_create`, `before_save`, `after_create`,
  `after_update`, `after_save`, `before_destroy`, `after_destroy`.
- `Model.problems` lists columns missing from the database.
- **Not supported on the bundled driver**; see above.

### Conversions

- **`:date`:** reads as `Date` and is stored as an ISO 8601 calendar date.
- **`:datetime`:** reads as `Time` and is stored as ISO 8601.
- **BLOB:** reads as a binary String.
- Checked by `probe/date_columns.rb` and `test/model_test.rb`, on CRuby and native FFI.

## Gates

| Gate | Command | Where |
|---|---|---|
| CRuby | `bundle exec rake test` and `ruby probe/probe.rb` | 3.3, 3.4, 4.0, every PR |
| Native FFI | `bin/probe` | macOS arm64, Linux amd64 |
| Native bundled | `bin/probe --bundled-sqlite` | macOS arm64, Linux amd64 |

The gates fail on any of: a test failure; a probe whose native output differs from
CRuby; a build that is refused or fails (`set -e`); or any output on `diff`.

Each mode writes to its own directory, build/ffi or build/bundled, so a CI run can keep
both as artifacts.

## Reporting

Report a bug on the repository's issue tracker. Include the probe or test that shows
it, both outputs, and `spinel --version`.

Report security problems privately to a maintainer, not in a public issue. GitHub
private vulnerability reporting should be turned on before 1.0.

Never attach a database that holds real data.
