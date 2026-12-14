require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/model"

class ObserverTest < Minitest::Test
  class Halt < Exception # rubocop:disable Lint/InheritException
  end

  class FakeClock
    attr_reader :now_us

    def initialize
      @now_us = 1000
    end

    def tick(delta = 10)
      @now_us += delta
    end
  end

  class Frame
    attr_reader :kind, :start_us, :meta
    attr_accessor :child_row_us

    def initialize(kind, start_us, meta)
      @kind = kind
      @start_us = start_us
      @meta = meta
      @child_row_us = 0
    end
  end

  # Self-contained observer conforming to profiling contract v1.
  class RecordingObserver
    attr_reader :hellos, :events, :calls

    def initialize(clock = FakeClock.new)
      @clock = clock
      @hellos = []
      @events = []
      @calls = []
      @stack = []
    end

    def hello(host, capabilities)
      @calls << [:hello, host, capabilities]
      @hellos << [host, capabilities]
    end

    def query_start(statement, operation, cache, source)
      t = @clock.tick(10)
      @calls << [:query_start, statement, operation, cache, source]
      @stack << Frame.new(:query, t, { statement: statement, operation: operation, cache: cache, source: source })
      @events << { kind: :query_start, statement: statement, operation: operation, cache: cache, source: source, t: t }
    end

    def query_finish(rows, outcome)
      t = @clock.tick(10)
      @calls << [:query_finish, rows, outcome]
      frame = @stack.pop
      dur = frame ? t - frame.start_us : -1
      sql_dur = frame ? dur - frame.child_row_us : -1
      @events << { kind: :query_finish, rows: rows, outcome: outcome, dur: dur, sql_dur: sql_dur,
                   meta: frame ? frame.meta : nil }
    end

    def phase_start(name)
      t = @clock.tick(10)
      @calls << [:phase_start, name]
      @stack << Frame.new(:phase, t, name)
      @events << { kind: :phase_start, name: name, t: t }
    end

    def phase_finish(outcome)
      t = @clock.tick(10)
      @calls << [:phase_finish, outcome]
      frame = @stack.pop
      dur = frame ? t - frame.start_us : -1
      if frame && frame.meta == "row" && !@stack.empty? && @stack.last.kind == :query
        @stack.last.child_row_us += dur
      end
      @events << { kind: :phase_finish, outcome: outcome, dur: dur }
    end

    def transaction_start(depth, source)
      t = @clock.tick(10)
      @calls << [:transaction_start, depth, source]
      @stack << Frame.new(:transaction, t, depth)
      @events << { kind: :transaction_start, depth: depth, source: source, t: t }
    end

    def transaction_finish(outcome)
      t = @clock.tick(10)
      @calls << [:transaction_finish, outcome]
      frame = @stack.pop
      dur = frame ? t - frame.start_us : -1
      @events << { kind: :transaction_finish, outcome: outcome, dur: dur, depth: frame ? frame.meta : nil }
    end

    def clear
      @events.clear
      @calls.clear
    end

    def open_count = @stack.length
  end

  class FailingObserver
    def initialize(fail_on = :all)
      @fail_on = fail_on
    end

    def hello(_host, _cap) = maybe_fail(:hello)
    def query_start(_s, _o, _c, _src) = maybe_fail(:query_start)
    def query_finish(_r, _out) = maybe_fail(:query_finish)
    def phase_start(_n) = maybe_fail(:phase_start)
    def phase_finish(_out) = maybe_fail(:phase_finish)
    def transaction_start(_d, _src) = maybe_fail(:transaction_start)
    def transaction_finish(_out) = maybe_fail(:transaction_finish)

    private

    def maybe_fail(kind)
      raise RuntimeError, "observer failed on #{kind}" if @fail_on == :all || @fail_on == kind
    end
  end

  class RecursiveObserver < RecordingObserver
    def initialize(db)
      super()
      @db = db
      @entered = 0
    end

    def query_start(statement, operation, cache, source)
      super
      @entered += 1
      @db.single_value("SELECT 1", []) if @entered == 1
    end

    def transaction_start(depth, source)
      super
      @db.single_value("SELECT 2", []) if depth == 1
    end
  end

  def setup
    @dir = Dir.mktmpdir("spinoff-obs")
    @path = File.join(@dir, "secret_path_canary.db")
    @db = Spinoff.sqlite(@path, busy_timeout: 0)
    @db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, price INTEGER)")
    @db[:items].insert(name: "Pen", price: 100)
    @db[:items].insert(name: "Pad", price: 200)
    @other = nil
  end

  def teardown
    @other&.close
    @db.close
    FileUtils.remove_entry(@dir)
  end

  def attach(clock = FakeClock.new)
    obs = RecordingObserver.new(clock)
    @db.observer = obs
    obs.clear
    obs
  end

  def test_nil_observer_default_and_no_fingerprinting_when_nil
    assert_nil @db.observer
    assert_equal 0, @db.observer_errors
    assert_equal 2, @db[:items].all.length
    assert_equal 2, @db[:items].count
    @db.transaction { @db[:items].where(name: "Pen").update(price: 110) }
    assert_equal({}, @db.instance_variable_get(:@statement_ids))
    assert_equal({}, @db.instance_variable_get(:@statement_ops))
  end

  def test_gemspec_has_no_profiler_or_road_dependency
    spec = Gem::Specification.load(File.expand_path("../spinoff.gemspec", __dir__))
    names = spec.runtime_dependencies.map(&:name)
    refute_includes names, "spin-profiler"
    refute_includes names, "spin_profiler"
    refute_includes names, "road"
  end

  def test_registration_hello_and_detach
    obs = RecordingObserver.new
    @db.observer = obs
    assert_equal obs, @db.observer
    assert_equal [["spinoff", "query,transaction,rows,phase"]], obs.hellos

    @db.observer = nil
    assert_nil @db.observer
    assert_equal 1, obs.hellos.length
    obs.clear
    @db[:items].all
    assert_empty obs.events
  end

  def test_cache_miss_hit_and_varying_binds_share_statement_id
    obs = attach
    assert_equal "Pen", @db[:items].where(id: 1).get(:name)
    assert_equal "Pad", @db[:items].where(id: 2).get(:name)
    assert_nil @db[:items].where(id: 99).get(:name)

    starts = obs.events.select { |e| e[:kind] == :query_start }
    finishes = obs.events.select { |e| e[:kind] == :query_finish }
    assert_equal 3, starts.length
    assert_equal 3, finishes.length
    assert_equal [starts[0][:statement]] * 3, starts.map { |e| e[:statement] }
    assert_operator starts[0][:statement], :>, 0
    assert_equal ["miss", "hit", "hit"], starts.map { |e| e[:cache] }
    assert_equal ["select", "select", "select"], starts.map { |e| e[:operation] }
    assert_equal [1, 1, 0], finishes.map { |e| e[:rows] }
    assert_equal ["ok", "ok", "ok"], finishes.map { |e| e[:outcome] }
    assert_equal 0, obs.open_count
  end

  def test_statement_cached_before_observer_attached_reports_hit
    @db.single_value("SELECT count(*) FROM items", [])
    obs = attach
    assert_equal 2, @db.single_value("SELECT count(*) FROM items", [])
    start = obs.events.find { |e| e[:kind] == :query_start }
    assert_equal "hit", start[:cache]
  end

  def test_exact_event_counts_without_double_counting
    obs = attach
    items = @db[:items]
    cases = [
      [:all, -> { items.all }, "select", 2],
      [:first, -> { items.order(:id).first }, "select", 1],
      [:count, -> { items.count }, "select", 1],
      [:get, -> { items.where(id: 1).get(:name) }, "select", 1],
      [:max, -> { items.max(:price) }, "select", 1],
      [:min, -> { items.min(:price) }, "select", 1],
      [:sum, -> { items.sum(:price) }, "select", 1],
      [:empty?, -> { items.empty? }, "select", 1],
      [:any?, -> { items.any? }, "select", 1],
      [:none?, -> { items.none? }, "select", 1],
      [:as_hash, -> { items.as_hash(:id) }, "select", 2],
      [:to_hash_groups, -> { items.to_hash_groups(:price) }, "select", 2],
      [:select_map, -> { items.order(:id).select_map(:name) }, "select", 2],
      [:select_rows, -> { items.order(:id).select_rows(:id, :name) }, "select", 2],
      [:select_hash, -> { items.select_hash(:id, :name) }, "select", 2],
      [:select_hash_groups, -> { items.select_hash_groups(:price, :name) }, "select", 2],
      [:fetch_all, -> { @db.fetch_all("SELECT * FROM items ORDER BY id") }, "select", 2],
      [:fetch_values, -> { @db.fetch_values("SELECT id FROM items ORDER BY id") }, "select", 2],
      [:table_exists?, -> { @db.table_exists?(:items) }, "select", 1],
      [:insert, -> { items.insert(name: "Ink", price: 300) }, "insert", 1],
      [:insert_conflict_skip, -> { items.insert_conflict.insert(name: "Ink", price: 300) }, "insert", 0],
      [:update, -> { items.where(name: "Ink").update(price: 350) }, "update", 1],
      [:delete, -> { items.where(name: "Ink").delete }, "delete", 1],
      [:run_single, -> { @db.run("PRAGMA user_version = 1") }, "pragma", -1],
      [:run_multi, -> { @db.run("CREATE TABLE a (id INTEGER); CREATE TABLE b (id INTEGER)") }, "ddl", -1]
    ]
    cases.each do |label, action, expected_op, expected_rows|
      obs.clear
      action.call
      assert_equal [:query_start, :query_finish], obs.events.map { |e| e[:kind] }, "event sequence for #{label}"
      assert_equal expected_op, obs.events[0][:operation], "operation for #{label}"
      assert_equal expected_rows, obs.events[1][:rows], "rows for #{label}"
      assert_equal "ok", obs.events[1][:outcome], "outcome for #{label}"
    end
  end

  def test_model_all_emits_one_query_without_row_phases
    db = @db
    model_class = Class.new(Spinoff::Model) do
      define_singleton_method(:db) { db }
      table :items
      column :id, :integer
      column :name, :string
      column :price, :integer
    end
    obs = attach
    records = model_class.order(:id).all
    assert_equal ["Pen", "Pad"], records.map(&:name)
    assert_equal [:query_start, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal 2, obs.events.last[:rows]
  ensure
    Spinoff::Model.subclasses_seen.delete(model_class) if model_class
  end

  def test_operation_classification_comments_whitespace_and_ctes
    obs = attach
    checks = [
      ["  \n\t SELECT 1", "select"],
      ["-- leading comment\nSELECT 1", "select"],
      ["/* block comment */ VALUES (1)", "select"],
      ["/* c1 */ -- c2\nINSERT INTO items (name, price) VALUES ('X', 1)", "insert"],
      ["REPLACE INTO items (name, price) VALUES ('X', 2)", "insert"],
      ["UPDATE items SET price = 3 WHERE name = 'X'", "update"],
      ["DELETE FROM items WHERE name = 'X'", "delete"],
      ["PRAGMA user_version", "pragma"],
      ["CREATE TABLE tmp_op (id INTEGER)", "ddl"],
      ["ALTER TABLE tmp_op ADD COLUMN x INTEGER", "ddl"],
      ["DROP TABLE tmp_op", "ddl"],
      ["VACUUM", "other"],
      ["EXPLAIN SELECT 1", "other"],
      ["WITH cte AS (SELECT 1) SELECT * FROM cte", "select"],
      ["WITH RECURSIVE c(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM c WHERE n<2) SELECT n FROM c", "select"],
      ["WITH \"select\" AS (SELECT 'DELETE') INSERT INTO items (name, price) VALUES ('Y', 9)", "insert"],
      ["WITH cte AS (SELECT 'Y' AS n) UPDATE items SET price = 10 WHERE name IN (SELECT n FROM cte)", "update"],
      ["WITH cte AS (SELECT 'Y' AS n) DELETE FROM items WHERE name IN (SELECT n FROM cte)", "delete"]
    ]
    checks.each do |sql, expected|
      obs.clear
      @db.run(sql)
      assert_equal expected, obs.events.first[:operation], "for SQL: #{sql}"
      assert_equal "unknown", obs.events.first[:cache]
      assert_equal(-1, obs.events.last[:rows])
    end
  end

  def test_fake_clock_isolates_row_block_time_from_sql_time
    clock_fast = FakeClock.new
    obs_fast = attach(clock_fast)
    @db.each_row("SELECT id FROM items ORDER BY id", []) { |_row| clock_fast.tick(50) }
    finish_fast = obs_fast.events.find { |e| e[:kind] == :query_finish }

    clock_slow = FakeClock.new
    obs_slow = attach(clock_slow)
    @db.each_row("SELECT id FROM items ORDER BY id", []) { |_row| clock_slow.tick(50_000) }
    finish_slow = obs_slow.events.find { |e| e[:kind] == :query_finish }

    assert_operator finish_slow[:dur], :>, 100_000
    assert_equal finish_fast[:sql_dur], finish_slow[:sql_dur]
    assert_equal 30, finish_slow[:sql_dur]

    # Same for each_values.
    obs_slow.clear
    @db.each_values("SELECT id FROM items ORDER BY id", []) { |_vals| clock_slow.tick(25_000) }
    vals_finish = obs_slow.events.find { |e| e[:kind] == :query_finish }
    assert_operator vals_finish[:dur], :>, 50_000
    assert_equal 30, vals_finish[:sql_dur]
  end

  def test_nested_identical_sql_reports_temporary_lease_and_preserves_cursor
    clock = FakeClock.new
    obs = attach(clock)
    sql = "SELECT id FROM items ORDER BY id"
    outer = []
    inner = []
    @db.each_row(sql, []) do |row|
      outer << row["id"]
      clock.tick(1000)
      inner << @db.fetch_all(sql).map { |r| r["id"] }
    end
    assert_equal [1, 2], outer
    assert_equal [[1, 2], [1, 2]], inner

    starts = obs.events.select { |e| e[:kind] == :query_start }
    assert_equal 3, starts.length
    assert_equal ["miss", "temporary", "temporary"], starts.map { |e| e[:cache] }
    assert_equal [starts[0][:statement]] * 3, starts.map { |e| e[:statement] }

    outer_finish = obs.events.last
    assert_equal :query_finish, outer_finish[:kind]
    assert_equal 2, outer_finish[:rows]
    assert_equal 30, outer_finish[:sql_dur]
    assert_equal 0, obs.open_count

    # Next run reuses the cached statement (hit).
    obs.clear
    assert_equal 2, @db.fetch_all(sql).length
    assert_equal "hit", obs.events.first[:cache]
  end

  def test_early_exit_break_return_throw_and_callback_error
    obs = attach
    sql = "SELECT id FROM items ORDER BY id"

    broke = @db.each_row(sql, []) { |row| break row["id"] }
    assert_equal 1, broke
    assert_equal [:query_start, :phase_start, :phase_finish, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal 1, obs.events.last[:rows]
    assert_equal "ok", obs.events.last[:outcome]
    assert_equal 0, obs.open_count

    obs.clear
    ret = -> { @db.each_values(sql, []) { |row| return row[0] } }.call
    assert_equal 1, ret
    assert_equal 1, obs.events.last[:rows]
    assert_equal "ok", obs.events.last[:outcome]

    obs.clear
    thrown = catch(:done) { @db.each_row(sql, []) { |row| throw :done, row["id"] } }
    assert_equal 1, thrown
    assert_equal 1, obs.events.last[:rows]
    assert_equal "ok", obs.events.last[:outcome]

    obs.clear
    assert_raises(ArgumentError) { @db.each_row(sql, []) { |_| raise ArgumentError, "cb boom" } }
    assert_equal [:query_start, :phase_start, :phase_finish, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal "error", obs.events[2][:outcome]
    assert_equal "error", obs.events[3][:outcome]
    assert_equal(-1, obs.events[3][:rows])
    assert_equal 0, obs.open_count
    assert_empty @db.instance_variable_get(:@leased)
  end

  def test_failed_prepare_and_failed_bind
    obs = attach
    assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT * FROM missing_table", []) }
    assert_equal [:query_start, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal "miss", obs.events[0][:cache]
    assert_equal(-1, obs.events[1][:rows])
    assert_equal "error", obs.events[1][:outcome]

    # Failed prepare was not cached, so retry is still a miss with the same statement ID.
    first_id = obs.events[0][:statement]
    obs.clear
    assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT * FROM missing_table", []) }
    assert_equal first_id, obs.events[0][:statement]
    assert_equal "miss", obs.events[0][:cache]

    obs.clear
    assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT ?", [1, 2]) }
    assert_equal [:query_start, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal(-1, obs.events[1][:rows])
    assert_equal "error", obs.events[1][:outcome]
    assert_empty @db.instance_variable_get(:@leased)
    assert_equal 7, @db.single_value("SELECT ?", [7])
  end

  def test_transactions_depth_exits_and_no_transaction_control_query_events
    obs = attach
    @db.transaction do
      @db[:items].insert(name: "A", price: 1)
      begin
        @db.transaction do
          @db[:items].insert(name: "B", price: 2)
          @db.transaction { @db[:items].insert(name: "C", price: 3) }
          raise RuntimeError, "undo inner"
        end
      rescue RuntimeError
        nil
      end
    end

    tx_events = obs.events.select { |e| e[:kind] == :transaction_start || e[:kind] == :transaction_finish }
    assert_equal [
      [:transaction_start, 1],
      [:transaction_start, 2],
      [:transaction_start, 3],
      [:transaction_finish, "ok"],
      [:transaction_finish, "rollback"],
      [:transaction_finish, "ok"]
    ], tx_events.map { |e| [e[:kind], e[:kind] == :transaction_start ? e[:depth] : e[:outcome]] }

    # Transaction control statements (BEGIN/SAVEPOINT/RELEASE/ROLLBACK/COMMIT) are NOT query events.
    query_ops = obs.events.select { |e| e[:kind] == :query_start }.map { |e| e[:operation] }
    assert_equal ["insert", "insert", "insert"], query_ops
    assert_equal 0, obs.open_count

    # rollback: true, break, return, throw, Halt
    obs.clear
    @db.transaction(rollback: true) { @db[:items].insert(name: "R", price: 1) }
    assert_equal "rollback", obs.events.last[:outcome]

    obs.clear
    res = @db.transaction { @db[:items].insert(name: "BRK", price: 1); break :broke }
    assert_equal :broke, res
    assert_equal "ok", obs.events.last[:outcome]

    obs.clear
    ret = -> { @db.transaction { @db[:items].insert(name: "RET", price: 1); return :ret } }.call
    assert_equal :ret, ret
    assert_equal "ok", obs.events.last[:outcome]

    obs.clear
    thrown = catch(:out) { @db.transaction { @db[:items].insert(name: "THR", price: 1); throw :out, :th } }
    assert_equal :th, thrown
    assert_equal "ok", obs.events.last[:outcome]

    obs.clear
    assert_raises(Halt) { @db.transaction { @db[:items].insert(name: "HLT", price: 1); raise Halt, "stop" } }
    assert_equal "rollback", obs.events.last[:outcome]
    assert_equal 0, @db.instance_variable_get(:@depth)
    assert_equal 0, obs.open_count
  end

  def test_busy_writer_failed_begin_and_failed_commit
    @other = Spinoff.sqlite(@path, busy_timeout: 0)
    obs = attach

    @other.run("BEGIN IMMEDIATE")
    ran = false
    assert_raises(Spinoff::DatabaseBusy) { @db.transaction(immediate: true) { ran = true } }
    refute ran
    assert_equal 0, @db.instance_variable_get(:@depth)
    assert_equal [:transaction_start, :transaction_finish], obs.events.map { |e| e[:kind] }
    assert_equal "error", obs.events.last[:outcome]

    obs.clear
    assert_raises(Spinoff::DatabaseBusy) { @db.write("INSERT INTO items (name, price) VALUES (?, ?)", ["Busy", 1]) }
    assert_equal [:query_start, :query_finish], obs.events.map { |e| e[:kind] }
    assert_equal "error", obs.events.last[:outcome]
    assert_equal(-1, obs.events.last[:rows])
    @other.run("COMMIT")

    # Failed COMMIT (normal end, break, return) in rollback journal mode.
    @other.run("BEGIN")
    @other.single_value("SELECT count(*) FROM items", [])
    begin
      obs.clear
      assert_raises(Spinoff::DatabaseBusy) { @db.transaction { @db[:items].insert(name: "FC1", price: 1) } }
      assert_equal "error", obs.events.last[:outcome]
      assert_equal 0, @db.instance_variable_get(:@depth)

      obs.clear
      assert_raises(Spinoff::DatabaseBusy) { @db.transaction { @db[:items].insert(name: "FC2", price: 1); break } }
      assert_equal "error", obs.events.last[:outcome]
      assert_equal 0, @db.instance_variable_get(:@depth)

      obs.clear
      assert_raises(Spinoff::DatabaseBusy) do
        -> { @db.transaction { @db[:items].insert(name: "FC3", price: 1); return :r } }.call
      end
      assert_equal "error", obs.events.last[:outcome]
      assert_equal 0, @db.instance_variable_get(:@depth)
    ensure
      @other.run("COMMIT")
    end

    assert_equal 0, obs.open_count
    assert_equal 2, @db[:items].count
    @db.transaction { @db[:items].insert(name: "AfterBusy", price: 9) }
    assert_equal 3, @db[:items].count
  end

  def test_replace_and_detach_mid_query_and_mid_transaction
    a = RecordingObserver.new
    b = RecordingObserver.new
    @db.observer = a
    a.clear
    @db.transaction do
      @db.observer = b
      b.clear
      @db.each_row("SELECT id FROM items ORDER BY id", []) do |row|
        @db.observer = nil if row["id"] == 1
        @db.single_value("SELECT 1", [])
      end
    end
    assert_equal [:transaction_start, :transaction_finish], a.events.map { |e| e[:kind] }
    assert_equal "ok", a.events.last[:outcome]
    assert_equal 0, a.open_count

    # b saw the each_row start, both row phases, and each_row finish; NOT SELECT 1 (observer was nil).
    assert_equal [:query_start, :phase_start, :phase_finish, :phase_start, :phase_finish, :query_finish],
                 b.events.map { |e| e[:kind] }
    assert_equal 2, b.events.last[:rows]
    assert_equal 0, b.open_count
  end

  def test_observer_errors_are_isolated_across_every_callback
    [:hello, :query_start, :query_finish, :phase_start, :phase_finish, :transaction_start, :transaction_finish, :all].each do |mode|
      db = Spinoff.sqlite(":memory:")
      db.run("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
      db.observer = FailingObserver.new(mode)
      db.transaction do
        db[:t].insert(name: "ok")
        rows = []
        db.each_row("SELECT name FROM t", []) { |r| rows << r["name"] }
        assert_equal ["ok"], rows
      end
      assert_equal ["ok"], db[:t].select_map(:name)
      assert_operator db.observer_errors, :>, 0, "expected observer_errors > 0 for #{mode}"
      assert_equal 0, db.instance_variable_get(:@depth)
      assert_empty db.instance_variable_get(:@leased)
      db.close
    end
  end

  def test_recursive_observer_does_not_loop_or_emit_self_events
    rec = RecursiveObserver.new(@db)
    @db.observer = rec
    rec.clear
    assert_equal 2, @db.transaction { @db[:items].count }
    assert_equal [:transaction_start, :query_start, :query_finish, :transaction_finish], rec.events.map { |e| e[:kind] }
    assert_equal 0, rec.open_count
  end

  def test_bounded_statement_ids_cap_and_close_cleanup
    db = Spinoff.sqlite(":memory:")
    obs = RecordingObserver.new
    db.observer = obs
    obs.clear
    cap = Spinoff::Database::MAX_STATEMENT_IDS
    (cap + 5).times { |i| db.run("SELECT #{i}") }

    assert_equal cap, db.instance_variable_get(:@statement_ids).size
    assert_equal cap, db.instance_variable_get(:@statement_ops).size
    starts = obs.events.select { |e| e[:kind] == :query_start }
    assert_equal cap + 5, starts.length
    assert_equal (1..cap).to_a, starts.first(cap).map { |e| e[:statement] }
    assert_equal [0, 0, 0, 0, 0], starts.last(5).map { |e| e[:statement] }
    assert_equal ["select"] * 5, starts.last(5).map { |e| e[:operation] }

    db.close
    assert_empty db.instance_variable_get(:@statement_ids)
    assert_empty db.instance_variable_get(:@statement_ops)
  end

  def test_redaction_and_scalar_only_callbacks
    obs = attach
    @db.run("CREATE TABLE secret_tbl_canary (id INTEGER PRIMARY KEY, pw TEXT UNIQUE)")
    @db[:secret_tbl_canary].insert(pw: "SECRET-BIND-CANARY")
    assert_raises(Spinoff::UniqueConstraintViolation) { @db[:secret_tbl_canary].insert(pw: "SECRET-BIND-CANARY") }
    assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT 'SECRET-SQL-CANARY' FROM no_such_tbl_canary", []) }

    canaries = ["secret_tbl_canary", "SECRET-BIND-CANARY", "SECRET-SQL-CANARY", "no_such_tbl_canary",
                "secret_path_canary", @path, @dir, "UNIQUE constraint"]
    obs.calls.each do |call|
      call[1..].each do |arg|
        assert(arg.is_a?(String) || arg.is_a?(Integer), "non-scalar observer arg: #{arg.inspect}")
        next unless arg.is_a?(String)
        canaries.each { |c| refute_includes arg, c, "leaked #{c} in #{call.inspect}" }
      end
    end
  end

  def test_equal_database_state_with_observer_off_on_and_failing
    results = [:off, :on, :failing].map do |mode|
      p = File.join(@dir, "state_#{mode}.db")
      db = Spinoff.sqlite(p, busy_timeout: 0)
      db.observer = RecordingObserver.new if mode == :on
      db.observer = FailingObserver.new(:all) if mode == :failing
      db.run("CREATE TABLE t (id INTEGER PRIMARY KEY, k TEXT UNIQUE, n INTEGER)")
      db.transaction do
        db[:t].insert(k: "a", n: 1)
        db[:t].insert(k: "b", n: 2)
        begin
          db.transaction do
            db[:t].insert(k: "c", n: 3)
            db[:t].insert(k: "a", n: 9)
          end
        rescue Spinoff::UniqueConstraintViolation
          nil
        end
        db[:t].where(k: "b").update(n: 20)
      end
      db.transaction(rollback: true) { db[:t].delete }
      rows = db[:t].order(:id).all
      db.close
      rows
    end
    assert_equal results[0], results[1]
    assert_equal results[0], results[2]
    assert_equal [{ "id" => 1, "k" => "a", "n" => 1 }, { "id" => 2, "k" => "b", "n" => 20 }], results[0]
  end
end
