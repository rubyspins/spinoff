require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# Competing writers: the error an app sees, how long it waits, and that the connection
# stays usable. probe/contention.rb runs the same races across processes on both runtimes.
class ContentionTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("spinoff-contention")
    @path = File.join(@dir, "shop.db")
    db = Spinoff.sqlite(@path)
    db.run("PRAGMA journal_mode = WAL")
    db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0))")
    db.run("CREATE TABLE orders (id INTEGER PRIMARY KEY, buyer TEXT NOT NULL UNIQUE)")
    db[:items].insert(id: 1, qty: 1)
    db.close
    @open = []
  end

  def teardown
    @open.each(&:close)
    FileUtils.remove_entry(@dir)
  end

  def connect(busy_ms, journal: nil)
    db = Spinoff.sqlite(@path)
    db.run("PRAGMA journal_mode = #{journal}") if journal
    db.run("PRAGMA busy_timeout = #{busy_ms}")
    @open << db
    db
  end

  def elapsed
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end

  def test_busy_is_a_sqlite_error_with_the_same_message
    holder = connect(0)
    holder.run("BEGIN IMMEDIATE")
    error = assert_raises(Spinoff::DatabaseBusy) { connect(0).run("BEGIN IMMEDIATE") }
    assert_kind_of Spinoff::SQLiteError, error # existing rescue SQLiteError still catches it
    refute_kind_of Spinoff::ConstraintViolation, error
    assert_match(/\Adatabase is locked/, error.message)
  end

  def test_busy_timeout_bounds_the_wait
    holder = connect(0)
    holder.run("BEGIN IMMEDIATE")
    waits = [0, 100, 300].map do |ms|
      waiter = connect(ms)
      seconds = elapsed { assert_raises(Spinoff::DatabaseBusy) { waiter.transaction(immediate: true) { flunk } } }
      [ms, seconds]
    end
    waits.each do |ms, seconds|
      assert_operator seconds, :>=, ms / 1000.0 * 0.9, "busy_timeout #{ms} gave up early (#{seconds}s)"
      assert_operator seconds, :<, ms / 1000.0 + 1.0, "busy_timeout #{ms} waited #{seconds}s"
    end
    puts "\n  busy waits on #{RUBY_PLATFORM}: " + waits.map { |ms, s| "#{ms}ms -> #{(s * 1000).round}ms" }.join(", ")
  end

  def test_stale_snapshot_is_busy_whatever_the_timeout
    reader = connect(2000)
    writer = connect(0)
    seconds = elapsed do
      assert_raises(Spinoff::DatabaseBusy) do
        reader.transaction do
          reader.single_value("SELECT qty FROM items", [])
          writer.run("UPDATE items SET qty = 0")
          reader.run("UPDATE items SET qty = qty - 1 WHERE qty > 0")
        end
      end
    end
    assert_operator seconds, :<, 1.0, "a stale snapshot cannot become a writer, so waiting does not help"
    assert_equal 0, reader.single_value("SELECT qty FROM items", []) # retry sees the new data
    reader.transaction { reader[:orders].insert(buyer: "after") } # and the handle still works
    assert_equal 1, reader[:orders].count
  end

  def test_busy_at_begin_leaves_the_connection_usable
    holder = connect(0)
    waiter = connect(0)
    holder.run("BEGIN IMMEDIATE")
    assert_raises(Spinoff::DatabaseBusy) { waiter.transaction(immediate: true) { flunk "block ran" } }
    holder.run("COMMIT")
    assert_equal :done, waiter.transaction(immediate: true) {
      waiter[:orders].insert(buyer: "w")
      :done
    }
    assert_equal 1, waiter[:orders].count
  end

  def test_failed_commit_rolls_back_and_the_connection_recovers
    reader = connect(0, journal: "DELETE")
    writer = connect(0)
    reader.each_values("SELECT qty FROM items", []) do |_row| # a SHARED lock while inside
      error = assert_raises(Spinoff::DatabaseBusy) do
        writer.transaction do
          writer.run("UPDATE items SET qty = 0")
          writer[:orders].insert(buyer: "lost")
        end # COMMIT needs EXCLUSIVE, which the open read prevents
      end
      assert_match(/locked/, error.message)
    end
    assert_equal 1, writer.single_value("SELECT qty FROM items", [])
    assert_equal 0, writer[:orders].count, "no partial records after a failed COMMIT"
    writer.transaction do
      begin
        writer.transaction do
          writer[:orders].insert(buyer: "x")
          writer[:orders].insert(buyer: "x")
        end
      rescue Spinoff::UniqueConstraintViolation
        nil
      end
      writer[:orders].insert(buyer: "kept")
    end
    assert_equal ["kept"], writer[:orders].all.map { |o| o["buyer"] }
  end

  def test_unique_is_not_busy
    db = connect(0)
    db[:orders].insert(buyer: "a")
    error = assert_raises(Spinoff::UniqueConstraintViolation) { db[:orders].insert(buyer: "a") }
    refute_kind_of Spinoff::DatabaseBusy, error
  end

  # The cross-process races: exactly one purchase in every scenario, the same on CRuby
  # as the native binary (bin/probe compares them).
  def test_process_races
    probe = File.expand_path("../probe/contention.rb", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, probe, File.join(@dir, "race.db"))
    assert status.success?, err
    sections = out.split(/^== /).reject(&:empty?)
    assert_equal 6, sections.length
    sections.each do |section|
      assert_match(/qty=0 orders=[AB]\n/, section, section)
      assert_match(/^exit A=0 B=0$/, section)
      refute_match(/no reply|closed|unknown command|sqlite: /, section)
    end
    assert_includes out, "B buys while A holds the lock: busy"
    assert_includes out, "B writes on its old snapshot: busy"
    assert_includes out, "B inserts one buyer twice: unique"
  end
end
