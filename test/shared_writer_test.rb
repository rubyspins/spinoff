require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "timeout"
require_relative "../lib/spinoff"

# SharedWriter: threads share a commit, but not each other's errors, hooks or fate.
class SharedWriterTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("spinoff-shared-writer")
    @path = File.join(@dir, "app.db")
    @db = Spinoff.sqlite(@path, journal_mode: "wal", busy_timeout: 5000)
    @db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL UNIQUE)")
    @db.run("CREATE TABLE kids (id INTEGER PRIMARY KEY, row_id INTEGER REFERENCES rows(id) DEFERRABLE INITIALLY DEFERRED)")
    @commits = 0
    @writer = Spinoff::SharedWriter.new(@path) { connect }
  end

  def teardown
    @writer.close
    @db.close
    Spinoff::FILE_WRITE_LOCKS.clear
    FileUtils.remove_entry(@dir)
  end

  def connect = Spinoff.sqlite(@path, journal_mode: "wal", synchronous: "normal", foreign_keys: true, busy_timeout: 5000)
  def add(db, who) = db[:rows].insert(who:)
  def names = @db[:rows].order(:who).select_map(:who)

  # Runs each block on its own thread so that all of them share the first one's commit: the
  # first keeps its turn until the others are waiting. Returns what each returned or raised.
  def together(*blocks)
    started = Queue.new
    go = Queue.new
    first = Thread.new do
      outcome do
        @writer.transaction do |db|
          started << true
          go.pop
          blocks.first.call(db)
        end
      end
    end
    started.pop
    rest = blocks.drop(1).each_with_index.map do |block, i|
      thread = Thread.new { outcome { @writer.transaction { |db| block.call(db) } } }
      wait_for { waiting == i + 1 }
      thread
    end
    go << true
    [first, *rest].map { |thread| Timeout.timeout(10) { thread.value } }
  end

  def outcome
    yield
  rescue StandardError => e
    e
  end

  def state = @writer.instance_variable_get(:@state)
  def waiting = state.waiting.length

  def wait_for = Timeout.timeout(5) { sleep 0.001 until yield }

  def test_keeps_the_pages_savepoints_may_restore_in_memory = assert_equal 2, @writer.transaction { |db| db.single_value("PRAGMA temp_store", []) }

  def test_a_lone_write_returns_its_value_once_committed
    assert_equal 1, @writer.transaction { |db| add(db, "a") }
    assert_equal ["a"], names
  end

  def test_waiting_threads_share_one_commit
    seen = nil
    versions = [@db.single_value("PRAGMA data_version", [])]
    results = together(->(db) { add(db, "a") }, ->(db) { add(db, "b") }, lambda { |db|
      seen = names
      add(db, "c")
    })
    versions << @db.single_value("PRAGMA data_version", [])
    assert_equal [1, 2, 3], results
    assert_equal [], seen, "nothing is visible outside before the commit"
    assert_equal %w[a b c], names
    assert_equal 1, versions[1] - versions[0], "one commit"
  end

  def test_an_error_undoes_only_its_own_block
    results = together(->(db) { add(db, "a") }, lambda { |db|
      add(db, "x")
      raise "mine"
    }, ->(db) { add(db, "a") }, ->(db) { add(db, "c") })
    assert_equal "mine", results[1].message
    assert_kind_of Spinoff::UniqueConstraintViolation, results[2]
    assert_equal %w[a c], names
  end

  def test_the_first_block_failing_leaves_the_others_alone
    results = together(lambda { |db|
      add(db, "a")
      raise "first"
    }, ->(db) { add(db, "b") })
    assert_equal "first", results[0].message
    assert_equal ["b"], names
  end

  def test_a_failed_commit_fails_everyone_in_it
    results = together(->(db) { add(db, "a") }, ->(db) { db[:kids].insert(row_id: 99) }, ->(db) { add(db, "c") })
    results.each { |result| assert_kind_of Spinoff::Error, result }
    assert_equal [], names
    @writer.transaction { |db| add(db, "after") }
    assert_equal ["after"], names
  end

  def test_when_sqlite_rolls_back_by_itself_no_one_is_told_the_wrong_thing
    results = together(->(db) { add(db, "a") }, lambda { |db|
      add(db, "b")
      db.run("ROLLBACK")
      raise "disk full"
    }, ->(db) { add(db, "c") })
    assert_kind_of Spinoff::Error, results[0]
    assert_equal "disk full", results[1].message
    assert_kind_of Integer, results[2]
    assert_equal ["c"], names
  end

  def test_hooks_run_on_their_own_thread_after_the_commit
    log = Queue.new
    hook = lambda do |db, name|
      me = Thread.current
      db.after_commit { log << [name, me == Thread.current, names.include?(name)] }
      db.after_rollback { log << [name, "rolled back"] }
      add(db, name)
    end
    together(->(db) { hook.call(db, "a") }, ->(db) { hook.call(db, "b") }, lambda { |db|
      hook.call(db, "x")
      raise "no"
    })
    assert_equal [["a", true, true], ["b", true, true], ["x", "rolled back"]], Array.new(3) { log.pop }.sort_by(&:first)
    assert_empty log
  end

  def test_a_transaction_inside_another_is_a_savepoint
    @writer.transaction do |db|
      add(db, "outer")
      assert_raises(RuntimeError) do
        @writer.transaction do |inner|
          add(inner, "inner")
          raise "undo"
        end
      end
    end
    assert_equal ["outer"], names
  end

  def test_leaving_the_block_early_keeps_its_writes
    @writer.transaction do |db|
      add(db, "a")
      break
    end
    together(->(db) { add(db, "b") }, lambda { |db|
      add(db, "c")
      next 7
    })
    assert_equal %w[a b c], names
  end

  def test_a_thread_killed_while_waiting_does_not_take_a_turn
    entered = Queue.new
    holder = Thread.new do
      @writer.transaction do |db|
        entered << 1
        wait_for { waiting == 2 }
        entered << 2
        wait_for { waiting == 1 }
        add(db, "a")
      end
    end
    entered.pop
    doomed = Thread.new { @writer.transaction { |db| add(db, "never") } }
    wait_for { waiting == 1 }
    last = Thread.new { @writer.transaction { |db| add(db, "b") } }
    entered.pop
    doomed.kill
    Timeout.timeout(5) { [holder, last].each(&:join) }
    assert_equal %w[a b], names
  end

  # The kill lands after the turn was handed over and before the thread runs, as a timeout can.
  def test_a_thread_killed_as_it_gets_the_turn_leaves_no_one_waiting
    [0, 1].each do |others|
      entered = Queue.new
      go = Queue.new
      first = Thread.new do
        @writer.transaction do |db|
          entered << 1
          go.pop
          add(db, "a#{others}")
        end
      end
      entered.pop
      doomed = Thread.new { @writer.transaction { |db| add(db, "never") } }
      wait_for { waiting == 1 }
      rest = Array.new(others) { Thread.new { @writer.transaction { |db| add(db, "b") } } }
      wait_for { waiting == 1 + others }
      @writer.define_singleton_method(:wake_next) do |state|
        super(state)
        doomed.kill if Thread.current == first
      end
      @writer.singleton_class.send(:private, :wake_next)
      go << 1
      Timeout.timeout(5) { [first, *rest].each(&:join) }
      doomed.join
      @writer.singleton_class.send(:remove_method, :wake_next)
      Timeout.timeout(5) { @writer.transaction { |db| add(db, "after#{others}") } }
    end
    assert_equal %w[a0 a1 after0 after1 b], names
  end

  def test_threads_killed_at_any_moment_leave_the_rest_working
    told = Queue.new
    150.times do |round|
      threads = Array.new(8) do |i|
        Thread.new do
          @writer.transaction { |db| add(db, "#{round}-#{i}") }
          told << "#{round}-#{i}"
        end
      end
      threads.sample(3).each do |thread|
        sleep(rand * 0.0006)
        thread.kill
      end
      Timeout.timeout(5) { threads.each(&:join) }
    end
    assert_empty Array.new(told.size) { told.pop } - names, "told it was committed, but it was not"
    Timeout.timeout(5) { @writer.transaction { |db| add(db, "last") } }
  end

  # The closing thread is next in line, so it gets its turn with their transaction still open.
  def test_closing_commits_what_others_are_waiting_for
    entered = Queue.new
    go = Queue.new
    writer = Thread.new do
      @writer.transaction do |db|
        entered << true
        go.pop
        add(db, "a")
      end
    end
    entered.pop
    closer = Thread.new { @writer.close }
    wait_for { waiting == 1 }
    go << true
    Timeout.timeout(5) { [writer, closer].each(&:join) }
    assert_equal ["a"], names
    @writer.transaction { |db| add(db, "b") }
    assert_equal %w[a b], names
  end

  def test_threads_that_write_and_close_do_not_wait_for_ever
    threads = Array.new(6) do |t|
      Thread.new do
        30.times do |i|
          @writer.transaction { |db| add(db, "#{t}-#{i}") }
          @writer.close if i % 3 == t % 3
        end
      end
    end
    Timeout.timeout(30) { threads.each(&:join) }
    assert_equal 180, names.length
  end

  def test_closing_within_a_transaction_is_refused
    @writer.transaction do |db|
      add(db, "a")
      assert_raises(Spinoff::SQLiteError) { @writer.close }
    end
    assert_equal ["a"], names
  end

  def test_a_failure_to_open_or_begin_leaves_the_next_writer_free
    broken = true
    writer = Spinoff::SharedWriter.new(@path) { broken ? raise(Spinoff::SQLiteError, "cannot open") : connect }
    assert_raises(Spinoff::SQLiteError) { writer.transaction { |db| add(db, "a") } }
    broken = false
    Timeout.timeout(5) { writer.transaction { |db| add(db, "b") } }
    writer.close
    assert_equal ["b"], names
  end

  def test_processes_and_threads_lose_nothing
    @writer.transaction { |db| add(db, "parent") }
    pids = 3.times.map do |p|
      fork do
        4.times.map { |t| Thread.new { 25.times { |i| @writer.transaction { |db| add(db, "#{p}-#{t}-#{i}") } } } }.each(&:join)
        exit!(0)
      rescue StandardError => e
        warn e.full_message
        exit!(1)
      end
    end
    Timeout.timeout(60) { pids.each { |pid| assert Process.wait2(pid)[1].success? } }
    assert_equal 301, @db[:rows].count
    assert_equal "ok", @db.single_value("PRAGMA integrity_check", [])
  end
end
