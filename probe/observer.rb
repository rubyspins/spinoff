# Optional Database#observer instrumentation parity probe: CRuby, native FFI and bundled
# SQLite must print the same lines (docs/contract.md, "Instrumentation").
#
#   ruby probe/observer.rb build/observer.db
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/observer.db"
[path, "#{path}-journal", "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }

# Deterministic fake clock so row callback time can be isolated from SQL time.
class FakeClock
  attr_reader :now_us

  def initialize
    @now_us = 1000
  end

  def tick(delta = 10)
    @now_us += delta
  end
end

class SpanFrame
  attr_reader :kind, :start_us, :meta
  attr_accessor :child_row_us

  def initialize(kind, start_us, meta)
    @kind = kind
    @start_us = start_us
    @meta = meta
    @child_row_us = 0
  end
end

# Contract-v1-shaped observer with a fake clock and span stack (no spin-profiler dependency).
class ProbeObserver
  attr_reader :events, :hello_calls, :raw_args

  def initialize(clock)
    @clock = clock
    @events = []
    @hello_calls = []
    @stack = []
    @raw_args = []
  end

  def hello(host, capabilities)
    @hello_calls << "#{host}:#{capabilities}"
    @raw_args << host << capabilities
  end

  def query_start(statement, operation, cache, source)
    t = @clock.tick(10)
    @raw_args << statement.to_s << operation << cache << source
    meta = "stmt=#{statement} op=#{operation} cache=#{cache} src=#{source}"
    @stack << SpanFrame.new("query", t, meta)
    @events << "query.start #{meta}"
  end

  def query_finish(rows, outcome)
    t = @clock.tick(10)
    @raw_args << rows.to_s << outcome
    frame = @stack.pop
    dur = frame ? t - frame.start_us : -1
    sql_dur = frame ? dur - frame.child_row_us : -1
    @events << "query.finish rows=#{rows} outcome=#{outcome} dur=#{dur} sql_dur=#{sql_dur}"
  end

  def phase_start(name)
    t = @clock.tick(10)
    @raw_args << name
    @stack << SpanFrame.new("phase", t, name)
    @events << "phase.start name=#{name}"
  end

  def phase_finish(outcome)
    t = @clock.tick(10)
    @raw_args << outcome
    frame = @stack.pop
    dur = frame ? t - frame.start_us : -1
    if frame && frame.meta == "row" && !@stack.empty? && @stack.last.kind == "query"
      @stack.last.child_row_us += dur
    end
    @events << "phase.finish outcome=#{outcome} dur=#{dur}"
  end

  def transaction_start(depth, source)
    t = @clock.tick(10)
    @raw_args << depth.to_s << source
    @stack << SpanFrame.new("transaction", t, depth.to_s)
    @events << "tx.start depth=#{depth} src=#{source}"
  end

  def transaction_finish(outcome)
    t = @clock.tick(10)
    @raw_args << outcome
    frame = @stack.pop
    dur = frame ? t - frame.start_us : -1
    @events << "tx.finish outcome=#{outcome} dur=#{dur}"
  end

  def clear
    @events.clear
  end
end

# Unrelated class (proves polymorphic observers without a shared superclass).
class BoomObserver
  def hello(_host, _capabilities) = raise(RuntimeError, "boom hello")
  def query_start(_s, _o, _c, _src) = raise(RuntimeError, "boom qstart")
  def query_finish(_r, _out) = raise(RuntimeError, "boom qfinish")
  def phase_start(_n) = raise(RuntimeError, "boom pstart")
  def phase_finish(_out) = raise(RuntimeError, "boom pfinish")
  def transaction_start(_d, _src) = raise(RuntimeError, "boom tstart")
  def transaction_finish(_out) = raise(RuntimeError, "boom tfinish")
end

# Calls back into the measured DB from inside its own callback; must not recurse.
class RecursiveObserver < ProbeObserver
  def initialize(clock, db)
    super(clock)
    @db = db
    @probes = 0
  end

  def query_start(statement, operation, cache, source)
    super
    @probes += 1
    @db.single_value("SELECT 1", []) if @probes == 1
  end
end

class ProbeHalt < Exception # rubocop:disable Lint/InheritException
end

def show(label, value) = puts("#{label}: #{value.inspect}")

# 1. Default nil observer adds no statement IDs and runs normally.
db = Spinoff.sqlite(path, busy_timeout: 0)
show "default observer", [db.observer.nil?, db.observer_errors]
db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, secret TEXT NOT NULL UNIQUE)")
show "nil statement ids", db.instance_variable_get(:@statement_ids).size

# 2. Attach observer -> hello, standalone SQL, cache miss/hit with varying binds.
clock = FakeClock.new
obs = ProbeObserver.new(clock)
db.observer = obs
show "hello", obs.hello_calls

items = db[:items]
obs.clear
items.insert(secret: "SECRET-CANARY-1")
items.insert(secret: "SECRET-CANARY-2")
show "varying bind inserts", obs.events

obs.clear
show "all rows", items.order(:id).all.length
show "all events", obs.events
obs.clear
show "all hit", items.order(:id).all.length
show "all hit events", obs.events

# 3. Direct run and multi-statement batch.
obs.clear
db.run("PRAGMA user_version = 7; CREATE TABLE extra (id INTEGER PRIMARY KEY)")
show "multi-stmt run", obs.events

# 4. Row block time isolated from SQL time using fake clock.
obs.clear
seen = []
db.each_row("SELECT id FROM items ORDER BY id", []) do |row|
  seen << row["id"]
  clock.tick(5000) # application work inside row callback
end
show "row isolation", [seen, obs.events]

# 5. Nested identical SQL -> temporary lease + outer cursor intact.
obs.clear
pairs = []
ids_sql = "SELECT id FROM items ORDER BY id"
db.each_row(ids_sql, []) do |outer|
  inner = db.fetch_all(ids_sql, []).map { |r| r["id"] }
  pairs << [outer["id"], inner]
end
show "nested lease", [pairs, obs.events]

# 6. Early exit (break) and callback error in each_row.
obs.clear
broke = db.each_row(ids_sql, []) { |row| break row["id"] }
show "break", [broke, obs.events]

obs.clear
raised = begin
  db.each_row(ids_sql, []) { |_row| raise ArgumentError, "SECRET-ERR-CANARY" }
  "none"
rescue ArgumentError => e
  e.message
end
show "callback error", [raised, obs.events]

# 7. Failed prepare and failed bind.
obs.clear
prep_err = begin
  db.single_value("SELECT * FROM no_such_table_SECRET", [])
  "none"
rescue Spinoff::SQLiteError
  "sqlite_error"
end
bind_err = begin
  db.single_value("SELECT ?", [1, 2])
  "none"
rescue Spinoff::SQLiteError
  "bind_error"
end
show "prep and bind errors", [prep_err, bind_err, obs.events]

# 8. Transactions: commit, nested rollback, rollback: true, break, Halt, busy BEGIN, busy COMMIT.
obs.clear
db.transaction do
  items.insert(secret: "tx-outer")
  begin
    db.transaction do
      items.insert(secret: "tx-inner")
      raise RuntimeError, "inner"
    end
  rescue RuntimeError
    nil
  end
end
show "nested rollback", [items.where(secret: "tx-inner").count, obs.events]

obs.clear
db.transaction(rollback: true) { items.insert(secret: "tx-rb") }
broke_tx = db.transaction { items.insert(secret: "tx-break"); break "broke" }
halted = begin
  db.transaction { items.insert(secret: "tx-halt"); raise ProbeHalt, "halt" }
  "none"
rescue ProbeHalt
  "halted"
end
show "tx exits", [broke_tx, halted, items.where(secret: ["tx-rb", "tx-break", "tx-halt"]).select_map(:secret), obs.events]

other = Spinoff.sqlite(path, busy_timeout: 0)
obs.clear
other.run("BEGIN IMMEDIATE")
busy_begin = begin
  db.transaction(immediate: true) { "ran" }
rescue Spinoff::DatabaseBusy
  "busy"
end
busy_write = begin
  db.write("INSERT INTO items (secret) VALUES (?)", ["SECRET-BUSY"])
rescue Spinoff::DatabaseBusy
  "busy"
end
other.run("COMMIT")
show "busy begin and write", [busy_begin, busy_write, db.instance_variable_get(:@depth), obs.events]

obs.clear
other.run("BEGIN")
other.single_value("SELECT count(*) FROM items", [])
busy_commit = begin
  db.transaction { items.insert(secret: "tx-fail-commit") }
rescue Spinoff::DatabaseBusy
  "busy"
end
busy_commit_break = begin
  db.transaction { items.insert(secret: "tx-fail-break"); break "broke" }
rescue Spinoff::DatabaseBusy
  "busy"
end
other.run("COMMIT")
show "busy commit", [busy_commit, busy_commit_break, db.instance_variable_get(:@depth), obs.events]
other.close

# 9. Replace and detach mid-transaction: finish goes to observer that saw start.
obs_a = ProbeObserver.new(FakeClock.new)
obs_b = ProbeObserver.new(FakeClock.new)
db.observer = obs_a
obs_a.clear
db.transaction do
  db.observer = obs_b
  obs_b.clear
  db.single_value("SELECT 42", [])
  db.observer = nil
end
show "swap a", obs_a.events
show "swap b", obs_b.events

# 10. Failing observer is isolated and counted; DB results stay intact.
boom = BoomObserver.new
db.observer = boom
before_count = items.count
items.insert(secret: "under-boom")
db.transaction { items.where(secret: "under-boom").delete }
show "boom isolated", [before_count, items.count, db.observer_errors]
db.observer = nil

# 11. Recursive observer does not infinitely recurse.
rec = RecursiveObserver.new(FakeClock.new, db)
db.observer = rec
rec.clear
show "recursive val", db.single_value("SELECT 99", [])
show "recursive events", rec.events
db.observer = nil

# 12. Redaction check: no secret canary, SQL text, path or error message reached observer.
leaked = []
canaries = ["SECRET-CANARY-1", "SECRET-CANARY-2", "SECRET-ERR-CANARY", "SECRET-BUSY",
            "no_such_table_SECRET", "SELECT", "INSERT", "CREATE TABLE", path]
joined = obs.raw_args.join(" ")
canaries.each { |c| leaked << c if joined.include?(c) }
show "leaked canaries", leaked

# 13. Equal DB state with observer off vs on.
path_off = "#{path}.off"
path_on = "#{path}.on"
[path_off, path_on].each { |f| File.delete(f) if File.exist?(f) }
off_db = Spinoff.sqlite(path_off)
on_db = Spinoff.sqlite(path_on)
on_db.observer = ProbeObserver.new(FakeClock.new)
[off_db, on_db].each do |d|
  d.run("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
  d.transaction do
    d[:t].insert(v: "a")
    d[:t].insert(v: "b")
    d[:t].where(v: "a").update(v: "aa")
  end
end
show "parity state", off_db[:t].order(:id).all == on_db[:t].order(:id).all
off_db.close
on_db.close
[path_off, path_on].each { |f| File.delete(f) if File.exist?(f) }

db.close
show "closed", true
