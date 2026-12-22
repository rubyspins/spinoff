# Several processes, one database

What happens when processes write the same SQLite file at once, and where an app may
safely retry. Every case below is exercised by `probe/contention.rb`, which forks two
workers and orders their steps through pipes. It runs on CRuby, natively and with the
bundled adapter, and the three outputs must match. `test/contention_test.rb` covers the
error classes and the bounded waits.

## Who owns a connection

- Open a connection in the process that uses it, after `fork`. A connection opened
  before forking and used in both processes shares SQLite's file locks between them.
  Road's server forks its workers after boot, so open lazily on the first query.
- Use one connection from one thread at a time. Spinoff keeps the transaction depth and
  prepared statements on the `Database` object.
- Set the busy timeout on every connection you open:
  `Spinoff.sqlite(path, busy_timeout: 2000)` ([connections.md](connections.md)). It is a per-connection setting, and the default
  is 0, which fails at once.
- WAL (`journal_mode: "wal"`) lets readers and one writer work at the same time,
  and persists in the file. Under the default rollback journal, a read blocks every
  writer's COMMIT.

## Threads of one process

Give each thread its own connection, and let them share a `write_lock:`: a `Mutex`, or
anything else with `lock` and `unlock`. Use one per database file and process, made before
the threads start:

```ruby
WRITES = Mutex.new
db = Spinoff.sqlite(path, busy_timeout: 2000, write_lock: WRITES) # in each thread
db.transaction(immediate: true) { ... }
```

An outermost `transaction(immediate: true)` holds the lock from `BEGIN` until `COMMIT` or
`ROLLBACK`, so the next thread begins as soon as the last one ends. Without it, every
thread waits in SQLite's busy handler, which sleeps and retries on a timer, and SQLite's
lock sits idle between them. An `insert`, `update` or `delete` outside a transaction holds it
too. Savepoints inside don't take the lock again, other transactions, `run` and writes with
`returning` don't take it at all, and it is free before `after_commit` blocks run. Other processes are
still kept apart by SQLite alone, so keep the busy timeout. Spinoff never makes the lock
itself: a `Mutex` would link Spinel's threaded runtime into apps that have no threads.

## Processes of one app

Threads of one process can share a `Mutex`, but processes cannot. Pass `write_lock: :file`
and the connections of every process that opens the same path take turns instead:

```ruby
db = Spinoff.sqlite(path, busy_timeout: 5000, write_lock: :file) # in each process and thread
db.transaction(immediate: true) { ... }
```

It is a `Mutex` for this process's threads and an `flock` on `path + "-writer"` for the
processes, so the loser of a race waits in the kernel and wakes the moment the holder lets
go. The alternative is SQLite's busy handler, which retries on a timer and, on CRuby, holds
the global interpreter lock while it sleeps, so every other thread of that process stops too.

- One lock per path per process: `Spinoff.file_write_lock(path)` returns it, and
  `Spinoff::FileWriteLock.new(path, lock_path: elsewhere)` puts the file somewhere else,
  for a read-only directory or a backup that must not copy it.
- It takes the lock exactly where a `Mutex` would (above): outermost immediate transactions
  and single writes, never `run`, savepoints or reads.
- A process that dies releases it, as it releases SQLite's own locks.
- It is safe to fork while it is held: the child opens its own handle and waits for the
  parent, rather than inheriting the parent's lock.
- Writers that do not share it (another app, the `sqlite3` command, a Rails app on the same
  file) are unaffected, so keep a busy timeout for them.

## The connections of an app with threads

A server with threads needs a connection for each, one to write on, and a way to know which
is which. `Spinoff::Connections` keeps them:

```ruby
require "spinoff/connections"

STORE = Spinoff::Connections.new("app.sqlite3") do |path, write_lock|
  Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 5000, write_lock: write_lock)
end

STORE.db[:users].where(id: 1).first       # this thread's connection
STORE.write do                            # a transaction; db is its connection meanwhile
  STORE.db[:messages].insert(body: "hi")
end
```

- With SQLite, `write` uses the process's one writing connection, a `SharedWriter` (below).
- With a `postgres://` URL, a thread writes on its own connection, and writers side by side.
  `write("name")` makes those that give the same name take turns.
- A `write` inside another joins it as a savepoint.
- Connections open on first use, in each process. Those of threads that have ended are closed
  when another thread opens one. `close` closes this thread's and the writing one: call it
  before a `fork`.

## Threads that share a commit

A small write spends most of its time around the write: taking the lock, reading pages that
another connection changed, committing. When several threads of a process write at once,
give the process one writing connection and let them share it:

```ruby
WRITER = Spinoff::SharedWriter.new(path) do
  Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", busy_timeout: 5000)
end

WRITER.transaction do |db|
  db[:messages].insert(body: "hi")
end                                # returns once it is committed
```

Threads that are already waiting write one after another in one transaction, and one commit
serves them all. A thread that writes alone commits at once.

- Each block runs on the thread that called. An error undoes only that block's writes.
- If the shared commit fails, every `transaction` in it raises: none of them was saved.
- `after_commit` blocks run on their own thread, after the commit.
- Use the `db` the block is given. Another connection cannot see its writes yet, and a write
  there would wait for this one.
- Keep blocks short: they run one at a time, and the lock is held until the commit.
- Processes take turns as with `write_lock: :file`, whose lock it uses. After a `fork` each
  process opens its own connection; close the parent's first.
- Its connection has `temp_store` set to memory: undoing one block needs the old copy of each
  page it changed, and SQLite would write those to a temporary file.

It helps when threads really do wait for each other. A process with one thread gains nothing.

## Keeping the write-ahead log out of requests

In WAL mode SQLite copies the log back into the database inside whichever COMMIT crosses
`wal_autocheckpoint` pages (1,000 by default), so one unlucky writer pays for everyone's
cleanup. Open the connections that serve requests with a high `autocheckpoint`, or 0, and
call `Database#checkpoint` from somewhere that is not answering a request:

```ruby
# in each request connection
db = Spinoff.sqlite(path, journal_mode: "wal", autocheckpoint: 0, write_lock: :file)

# once, in a jobs process or a plain Thread, on its own connection
keeper = Spinoff.sqlite(path, write_lock: :file)
loop { keeper.checkpoint; sleep 0.25 }
```

`checkpoint` runs a PASSIVE pass, which copies what it can while reads and writes go on.
That alone never shortens the file, and a copied log is only reused from its start once a
writer finds it fully copied, which under steady writes it never does. So past
`truncate_above:` pages (2,048 by default) it follows with a TRUNCATE, which empties the
file. TRUNCATE needs a moment with no other writer, so it runs holding the connection's
`write_lock` and writers queue for it; without one it gives up when a writer is in the way
and leaves the log for the next call. It returns the log's length in pages.

- Use its own connection, not one serving requests: a statement left mid-row holds a read
  snapshot, and no checkpoint can pass it.
- One process should do this for a database file.
- `autocheckpoint: 0` means nothing bounds the log if your checkpointer stops. A high value,
  say 50,000 pages, keeps SQLite's own as a backstop at a size no ordinary request reaches.
- Durability does not change: `synchronous` still decides that.

## The error

`Spinoff::DatabaseBusy` (a `Spinoff::SQLiteError`, message `database is locked`) means
one of three things:

| Situation | Waits for the busy timeout? |
| --- | --- |
| Another connection holds the write lock (`BEGIN IMMEDIATE`, or a write in progress) | yes, then raises |
| This transaction read a WAL snapshot and another process has since committed, so it can no longer become a writer | no, raises at once |
| Rollback journal: this COMMIT needs an exclusive lock while another connection is reading | yes, then raises |

SQLite reports all three with the same message, so Spinoff cannot tell them apart.
Sequel calls the second one `SerializationFailure`. Constraint failures stay separate:
`DatabaseBusy` is never a `ConstraintViolation`.

## What `transaction` does when it is raised

The whole transaction is gone and nothing is half written. Spinoff rolls back. If
SQLite already rolled back, nothing is left to undo, and the first error is raised.
After a failed COMMIT, the transaction's writes do not appear either. The same `Database`
keeps working: the next `transaction`, nested savepoints included, starts clean.

## Retrying

Retry the whole transaction block, never one statement inside it. The block's reads
belong to the snapshot that failed. Spinoff never replays a block by itself, because
only the app knows whether the block is safe to run twice (no emails, no HTTP calls).

```ruby
def purchase(db, buyer)
  attempts = 0
  begin
    db.transaction(immediate: true) do
      in_stock = db[:items].where(id: 1).where(Spinoff[:qty] > 0)
      raise SoldOut if in_stock.update(qty: Spinoff[:qty] - 1) == 0 # rows changed
      db[:orders].insert(item_id: 1, buyer: buyer)
    end
  rescue Spinoff::DatabaseBusy
    attempts += 1
    retry if attempts < 3
    raise
  end
end
```

- Use `transaction(immediate: true)` when the block reads and then writes. It takes the
  write lock first, so it waits for the busy timeout instead of failing on a stale
  snapshot.
- Write stock changes as one conditional `update` and check the number of rows it returns.
  Reading the quantity first and writing it back loses updates.
- Leave a uniqueness failure (`UniqueConstraintViolation`) alone: it is an answer, not
  a busy database.

## Cursors

A statement left on a row holds its read snapshot. In WAL mode, that connection's writes
then fail with `DatabaseBusy` once another process has committed, and the log cannot be
checkpointed past it. In rollback-journal mode it blocks every other writer's COMMIT.
Finish iterating (or `reset` the statement) before writing. `PRAGMA wal_checkpoint(TRUNCATE)`
reports 0 (not busy) once no reader is open.

A query may run another query from its row callback, including one with the same SQL
text (the same dataset, or a lookup repeated for every row). The cached statement for
that text stays with the outer loop until the loop returns, breaks or raises. The inner
query gets a temporary statement, which is finalized as soon as it finishes. Rows are
still read one at a time; nothing is loaded into memory first. Each statement is reset
when its query exits, so nesting leaves no snapshot open.

## Not covered here

Connection pools, throughput tuning, and choosing busy timeouts under load. Connection
settings are in [connections.md](connections.md).
