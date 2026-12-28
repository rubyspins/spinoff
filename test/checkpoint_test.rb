require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# Database#checkpoint and the autocheckpoint option: the log is copied back and its space
# reclaimed away from requests, without losing a row.
class CheckpointTest < Minitest::Test
  PAGES = 3000

  def setup
    @dir = Dir.mktmpdir("spinoff-checkpoint")
    @path = File.join(@dir, "app.db")
    @open = []
  end

  def teardown
    @open.each do |db|
      db.close
    rescue StandardError
      nil
    end
    Spinoff::FILE_WRITE_LOCKS.clear
    FileUtils.remove_entry(@dir)
  end

  def connect(**options)
    db = Spinoff.sqlite(@path, journal_mode: "wal", synchronous: "normal", busy_timeout: 2000, **options)
    @open << db
    db
  end

  def wal_bytes = File.exist?("#{@path}-wal") ? File.size("#{@path}-wal") : 0

  def fill(db, rows = PAGES)
    db.run("CREATE TABLE IF NOT EXISTS rows (id INTEGER PRIMARY KEY, v TEXT NOT NULL)")
    rows.times { db[:rows].insert(v: "x" * 400) }
  end

  def test_autocheckpoint_is_applied_and_checked
    db = connect(autocheckpoint: 0)
    assert_equal 0, db.single_value("PRAGMA wal_autocheckpoint", [])
    assert_equal 5000, connect(autocheckpoint: 5000).single_value("PRAGMA wal_autocheckpoint", [])
  end

  def test_autocheckpoint_refuses_a_bad_value
    assert_raises(ArgumentError) { Spinoff.sqlite(@path, autocheckpoint: -1) }
    assert_raises(ArgumentError) { Spinoff.sqlite(@path, autocheckpoint: "lots") }
  end

  def test_without_the_option_sqlite_still_checkpoints_inside_a_commit
    db = connect # SQLite's own 1,000-page autocheckpoint
    fill(db)
    assert_operator wal_bytes, :<, 8 * 1024 * 1024, "the log grew past SQLite's own limit"
  end

  def test_checkpoint_copies_the_log_and_reclaims_its_space
    db = connect(autocheckpoint: 0)
    fill(db)
    grew = wal_bytes
    assert_operator grew, :>, 4 * 1024 * 1024, "autocheckpoint: 0 did not let the log grow"

    assert_equal 0, db.checkpoint(truncate_above: 1024)
    assert_equal 0, wal_bytes
    assert_equal PAGES, db[:rows].count
    assert_equal "ok", db.single_value("PRAGMA integrity_check", [])
  end

  def test_a_short_log_is_left_alone
    db = connect(autocheckpoint: 0)
    fill(db, 50)
    before = wal_bytes
    assert_operator before, :>, 0
    db.checkpoint(truncate_above: 100_000) # copies, does not truncate
    assert_equal before, wal_bytes
  end

  def test_rows_survive_a_checkpoint_from_another_connection
    writer = connect(autocheckpoint: 0)
    fill(writer)
    keeper = connect(autocheckpoint: 0)
    assert_equal 0, keeper.checkpoint(truncate_above: 1024)
    assert_equal PAGES, writer[:rows].count
    assert_equal PAGES, keeper[:rows].count
  end

  def test_a_competing_writer_does_not_lose_the_log_or_the_rows
    writer = connect(autocheckpoint: 0, write_lock: :file)
    fill(writer)
    keeper = connect(autocheckpoint: 0, write_lock: :file)

    # Writes keep coming for as long as this flag is set, so they are certainly still
    # running when the checkpoint starts: the point is that the two take turns through the
    # write lock instead of the checkpoint giving up on a busy database.
    writing = true
    written = 0
    writes = Thread.new do
      while writing
        writer.transaction(immediate: true) { writer[:rows].insert(v: "live") }
        written += 1
      end
    end
    sleep 0.05 until written > 10 # writes are flowing before the checkpoint begins
    left = keeper.checkpoint(truncate_above: 512)
    during = written
    writing = false
    assert writes.join(30), "writes stalled while the checkpoint ran"

    assert_operator during, :>, 10, "no writes overlapped the checkpoint"
    assert_equal 0, left, "the checkpoint gave up while a writer was going"
    keeper.checkpoint(truncate_above: 512)
    assert_equal PAGES + written, writer[:rows].count
    assert_equal "ok", writer.single_value("PRAGMA integrity_check", [])
  end

  def test_checkpoint_refuses_a_bad_threshold
    db = connect
    assert_raises(ArgumentError) { db.checkpoint(truncate_above: -1) }
    assert_raises(ArgumentError) { db.checkpoint(truncate_above: nil) }
  end
end
