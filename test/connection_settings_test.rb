require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# Spinoff.sqlite's connection options: applied on each open, read back, validated first.
# probe/connections.rb prints the same inventory on both runtimes.
class ConnectionSettingsTest < Minitest::Test
  OPTIONS = { journal_mode: "wal", synchronous: "normal", foreign_keys: true, busy_timeout: 1500 }.freeze

  def setup
    @dir = Dir.mktmpdir("spinoff-settings")
    @path = File.join(@dir, "app.db")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def pragma(db, name) = db.single_value("PRAGMA #{name}", [])

  def test_no_options_keep_sqlites_defaults
    db = Spinoff.sqlite(@path)
    assert_equal [0, 0, 2, "delete"], %w[foreign_keys busy_timeout synchronous journal_mode].map { |n| pragma(db, n) }
    db.close
  end

  def test_options_are_applied_and_read_back
    db = Spinoff.sqlite(@path, **OPTIONS)
    assert_equal [1, 1500, 1, "wal"], %w[foreign_keys busy_timeout synchronous journal_mode].map { |n| pragma(db, n) }
    db.close
  end

  def test_per_connection_settings_do_not_carry_over_but_wal_does
    Spinoff.sqlite(@path, **OPTIONS).close
    db = Spinoff.sqlite(@path)
    assert_equal 0, pragma(db, "foreign_keys")
    assert_equal 0, pragma(db, "busy_timeout")
    assert_equal "wal", pragma(db, "journal_mode") # stored in the file
    db.close
  end

  def test_memory_and_locking_options
    db = Spinoff.sqlite(@path, journal_mode: "wal", cache_size: -4096, mmap_size: 1_048_576, temp_store: "memory", locking_mode: "exclusive")
    assert_equal [-4096, 1_048_576, 2, "exclusive"], %w[cache_size mmap_size temp_store locking_mode].map { |n| pragma(db, n) }
    db.run("CREATE TABLE t (id INTEGER)")
    other = Spinoff.sqlite(@path)
    assert_raises(Spinoff::DatabaseBusy) { other[:t].count }
    other.close
    db.close
    db = Spinoff.sqlite(@path)
    assert_equal ["normal", 0], [pragma(db, "locking_mode"), db[:t].count]
    db.close
  end

  def test_invalid_options_raise_before_opening
    [{ foreign_keys: "yes" }, { busy_timeout: -1 }, { busy_timeout: 1.5 }, { journal_mode: "fast" },
     { synchronous: "sometimes" }, { cache_size: "big" }, { mmap_size: -1 }, { temp_store: "disk" }, { locking_mode: "shared" }].each do |options|
      assert_raises(ArgumentError, options.inspect) { Spinoff.sqlite(@path, **options) }
    end
    refute File.exist?(@path)
  end

  def test_read_only_refuses_a_journal_mode_but_takes_the_rest
    Spinoff.sqlite(@path, journal_mode: "wal").close
    assert_raises(ArgumentError) { Spinoff.sqlite(@path, readonly: true, journal_mode: "delete") }
    db = Spinoff.sqlite(@path, readonly: true, foreign_keys: true, busy_timeout: 50)
    assert_equal [1, 50], [pragma(db, "foreign_keys"), pragma(db, "busy_timeout")]
    assert_equal "wal", pragma(db, "journal_mode")
    db.close
  end

  def test_a_setting_sqlite_refuses_raises
    error = assert_raises(Spinoff::SQLiteError) { Spinoff.sqlite(":memory:", journal_mode: "wal") }
    assert_match(/journal_mode wal was not applied: the connection reports memory/, error.message)
  end

  def test_enforced_foreign_keys_reject_a_missing_reference
    db = Spinoff.sqlite(@path, foreign_keys: true)
    db.run("CREATE TABLE authors (id INTEGER PRIMARY KEY)")
    db.run("CREATE TABLE books (id INTEGER PRIMARY KEY, author_id INTEGER REFERENCES authors)")
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { db[:books].insert(author_id: 9) }
    db.close
  end

  def test_busy_timeout_option_bounds_the_wait
    holder = Spinoff.sqlite(@path, journal_mode: "wal")
    holder.run("BEGIN IMMEDIATE")
    waiter = Spinoff.sqlite(@path, busy_timeout: 150)
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Spinoff::DatabaseBusy) { waiter.run("BEGIN IMMEDIATE") }
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    assert_operator waited, :>=, 0.13
    assert_operator waited, :<, 1.5
    holder.run("ROLLBACK")
    [holder, waiter].each(&:close)
  end

  def test_foreign_keys_survive_successful_and_failed_migrations
    db = Spinoff.sqlite(@path, foreign_keys: true)
    db.run("CREATE TABLE books (id INTEGER PRIMARY KEY)")
    good = [Spinoff::Migration.new(1) { |schema| schema.add_column(:books, :title, :text) }]
    assert_equal 1, Spinoff::Migrator.run(db, good)
    assert_equal 1, pragma(db, "foreign_keys")
    broken = good + [Spinoff::Migration.new(2) { |schema| schema.run("CREATE TABLE books (id INTEGER)") }]
    assert_raises(Spinoff::SQLiteError) { Spinoff::Migrator.run(db, broken) }
    assert_equal 1, Spinoff::Migrator.current(db)
    assert_equal 1, pragma(db, "foreign_keys")
    db.close
  end

  # Processes opening one WAL file at the same moment, right after its last connection
  # closed: one of them rebuilds the WAL index under a lock, and the others wait for it
  # within busy_timeout. With journal_mode applied before busy_timeout, some of the opens
  # failed at once with "database is locked" (35 of 240 in the run that found it).
  def test_simultaneous_opens_wait_for_each_other
    Spinoff.sqlite(@path, journal_mode: "wal").tap { |db| db.run("CREATE TABLE t (x INTEGER)") }.close
    failed = 0
    10.times do
      reader, writer = IO.pipe
      pids = Array.new(8) do
        fork do
          writer.close
          reader.read(1)
          begin
            db = Spinoff.sqlite(@path, **OPTIONS)
            db.write("INSERT INTO t (x) VALUES (?)", [1])
            db.close
            exit!(0)
          rescue Spinoff::SQLiteError
            exit!(1)
          end
        end
      end
      reader.close
      writer.write("x" * 8)
      writer.close
      pids.each do |pid|
        Process.wait(pid)
        failed += 1 unless $?.success?
      end
    end
    assert_equal 0, failed
    db = Spinoff.sqlite(@path)
    assert_equal 80, db.single_value("SELECT count(*) FROM t", [])
    db.close
  end

  def test_a_child_opens_its_own_connection_with_the_same_options
    Spinoff.sqlite(@path, **OPTIONS).close # nothing open across the fork
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      db = Spinoff.sqlite(@path, **OPTIONS)
      writer.write([pragma(db, "foreign_keys"), pragma(db, "busy_timeout")].join(","))
      db.close
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal "1,1500", reader.read
    Process.wait(pid)
    assert_equal 0, $?.exitstatus
  end
end
