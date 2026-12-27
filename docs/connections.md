# Opening connections

SQLite keeps some settings in the database file and the rest on each connection.
Spinoff opens connections with SQLite's defaults, so an app that wants foreign keys
enforced or a busy timeout has to ask on every open: in every worker, after every
reconnect, in every child process.

## The recipe

```ruby
def connect
  Spinoff.sqlite(ENV.fetch("DATABASE_PATH"),
                 journal_mode: "wal",      # stored in the file; harmless to repeat
                 synchronous: "normal",    # per connection; with WAL, durable across app crashes
                 foreign_keys: true,       # per connection; off by default
                 busy_timeout: 2000)       # per connection, in milliseconds; 0 by default
end
```

Call it after `fork`, lazily, in the process that will use the connection (Road's server
forks its workers after boot). Each option is applied before anything else runs and then
read back:

- Invalid values (`busy_timeout: -1`, `journal_mode: "fast"`) raise `ArgumentError`
  before the file is opened, so no empty database is created.
- A value SQLite does not take (WAL on `":memory:"`) raises `Spinoff::SQLiteError`, and
  the connection is closed first.
- `readonly: true` takes `foreign_keys:` and `busy_timeout:`, but refuses `journal_mode:`.
  A read-only connection must not switch another app's database to WAL.
- `cache_size:` (pages, or KiB when negative), `mmap_size:` (bytes) and `temp_store:` (`"memory"`)
  trade memory for fewer reads. SQLite may map less than you ask, so `mmap_size` is not read back.
- `locking_mode: "exclusive"` keeps the file locked from the first read on. Use it only where one
  connection of one process is all that ever opens the database: any other gets `DatabaseBusy`.
- Leave an option out to keep SQLite's default. Spinoff changes nothing by itself, so
  existing apps keep their durability settings.

## What each connection starts with

Read back with `PRAGMA` on CRuby (sqlite3 gem 2.10.2, SQLite 3.54.1), natively (system
SQLite 3.43.2) and with the bundled adapter, all identical (`probe/connections.rb`):

| Connection | foreign_keys | busy_timeout | synchronous | journal_mode |
| --- | --- | --- | --- | --- |
| New file, no options | 0 | 0 | 2 (full) | delete |
| With the recipe's options | 1 | 2000 | 1 (normal) | wal |
| A second connection, `synchronous: "full"` | 0 | 0 | 2 | wal |
| Reopened with the options | 1 | 2000 | 1 | wal |
| Read-only, `foreign_keys:`, `busy_timeout:`, `synchronous: "normal"` | 1 | 100 | 1 | wal |
| `":memory:"` | per options | 0 | 2 | memory |
| A child process, with the options | 1 | 2000 | 1 | wal |

`journal_mode = wal` persists in the file. `foreign_keys` and `busy_timeout` never carry
over. The WAL default for `synchronous` varies by SQLite build. CI observed NORMAL
with the sqlite3 gem and FULL with Ubuntu's system library. The probe explicitly
requests FULL on a second connection and checks the first still uses NORMAL.

`Spinoff::Migrator.run` turns foreign keys off while migrations run and restores the
connection's setting afterwards, also when a migration fails.

## Statement cache

Each connection prepares a statement once per SQL text and reuses it. It keeps at most 256,
least recently used first; one more finalizes the oldest. A statement that a running query
is still stepping (a nested query's outer loop) is never finalized, so the cache can pass
the cap until that query finishes.

```ruby
db = Spinoff.sqlite("app.sqlite3", statement_cache_size: 512) # also Spinoff.postgres
db.statement_cache_size = 64  # finalizes the oldest past 64 now
db.cached_statement_count     # => statements held now
```

The cap must be a positive Integer, or `ArgumentError` is raised. Bind values with `?`
instead of writing them into SQL: every distinct text is a new statement, and a cache full
of one-off texts gets no hits. Array `where` renders `IN (?, ?, ...)`, one text per list
length.

## fork

Close every connection before forking, and open new ones in the child. SQLite's locks
belong to the process, and its bookkeeping of them does not survive `fork`. On a native
build, a child that opens the same WAL database while the parent still holds
connections gets `locking protocol` on its first query. The sqlite3 gem on CRuby hides
this: it warns, then closes the inherited connections in the child. Do not rely on it.

## A cache that follows the data

`db.data_version` is an Integer that changes when another connection commits, on SQLite and
PostgreSQL. A cache may keep what it read for as long as it stays the same:

```ruby
require "spinoff/data_version"

DATA = Spinoff::DataVersion.new { Spinoff.sqlite("app.sqlite3", readonly: true) }
DATA.version
```

`DataVersion` keeps a connection of its own in each process, for all its threads. It opens on
the first call, which with SQLite has to come after forking, as for any connection. Compare
versions only within a process. PostgreSQL's also changes with commits to the server's other
databases, which empties a cache more often than needed but never too late.

`ReadCache` keeps the values themselves, in the process and until anyone commits:

```ruby
require "spinoff/read_cache"

READS = Spinoff::ReadCache.new(entries: 512) { Spinoff.sqlite("app.sqlite3", readonly: true) }

READS.fetch("room:1") { DB[:rooms].where(id: 1).first }
READS.pinned do # checks for commits once, for everything a page fetches
  READS.fetch("room:1") { DB[:rooms].where(id: 1).first }
end
```

Every caller gets the same object, so don't change it. Don't `fetch` within a transaction: what it
wrote may be rolled back, and a rollback empties nothing.
