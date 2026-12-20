require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# write_lock: the threads of one process take turns at the write lock in Ruby, so none of
# them waits on SQLite's. probe/threads.rb runs the same writers natively.
class WriteLockTest < Minitest::Test
  # Counts how often it was taken.
  class CountingLock
    attr_reader :taken, :held

    def initialize
      @taken = 0
      @held = false
    end

    def lock
      @taken += 1
      @held = true
    end

    def unlock = @held = false
  end

  def setup
    @dir = Dir.mktmpdir("spinoff-write-lock")
    @path = File.join(@dir, "notes.db")
    db = Spinoff.sqlite(@path, journal_mode: "wal")
    db.run("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
    db.close
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_threads_sharing_a_lock_never_meet_at_sqlites_lock
    lock = Mutex.new
    opened = Queue.new
    go = Queue.new
    done = Queue.new
    closing = Queue.new
    threads = Array.new(4) do |t|
      Thread.new do
        # Opening a WAL file while another connection commits, or closing one (it tries a
        # checkpoint), can refuse a writer before the lock is ever reached. So the timeout is
        # 0 only between every writer being open and every writer being done.
        begin
          db = Spinoff.sqlite(@path, busy_timeout: 3000, write_lock: lock)
        ensure
          opened << t
        end
        go.pop
        db.run("PRAGMA busy_timeout = 0")
        25.times do |n|
          db.transaction(immediate: true) do
            db[:notes].insert(body: "#{t}-#{n}")
            sleep 0.001 # lets another thread try to begin
            db.transaction { db[:notes].insert(body: "#{t}-#{n} again") } # a savepoint
          end
        end
      ensure
        done << t
        closing.pop
        db&.close
      end
    end
    4.times { opened.pop }
    4.times { go << true }
    4.times { done.pop }
    4.times { closing << true }
    threads.each(&:join)
    assert_equal 200, count
  end

  def test_only_an_outermost_immediate_transaction_takes_the_lock
    lock = CountingLock.new
    db = Spinoff.sqlite(@path, write_lock: lock)
    db.transaction { db[:notes].insert(body: "deferred") }
    assert_equal 0, lock.taken
    db.transaction(immediate: true) do
      db.transaction(immediate: true) { db[:notes].insert(body: "nested") }
    end
    assert_equal 1, lock.taken
    db.close
  end

  def test_the_lock_is_free_when_after_commit_blocks_run
    lock = CountingLock.new
    db = Spinoff.sqlite(@path, write_lock: lock)
    held = nil
    db.transaction(immediate: true) { db.after_commit { held = lock.held } }
    assert_equal false, held
    db.close
  end

  def test_the_lock_is_free_after_a_rollback_or_a_break
    lock = Mutex.new
    db = Spinoff.sqlite(@path, write_lock: lock)
    assert_raises(RuntimeError) { db.transaction(immediate: true) { raise "no" } }
    refute lock.locked?
    db.transaction(immediate: true) do
      db[:notes].insert(body: "kept")
      break
    end
    refute lock.locked?
    assert_equal 1, count
    db.close
  end

  def test_a_write_outside_a_transaction_takes_the_lock_once
    lock = CountingLock.new
    db = Spinoff.sqlite(@path, write_lock: lock)
    assert_equal 1, db[:notes].insert(body: "one")
    db[:notes].where(id: 1).update(body: "two")
    assert_equal 2, lock.taken
    refute lock.held

    db.transaction(immediate: true) { db[:notes].insert(body: "three") }
    assert_equal 3, lock.taken
    db[:notes].count
    assert_equal 3, lock.taken

    assert_raises(Spinoff::SQLiteError) { db[:notes].insert(body: nil) }
    refute lock.held
  ensure
    db&.close
  end

  private

  def count
    db = Spinoff.sqlite(@path)
    db.single_value("SELECT count(*) FROM notes", [])
  ensure
    db.close
  end
end
