require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# FileWriteLock: processes writing one file take turns, a fork gets its own handle, and a
# writer that dies leaves the lock free.
class FileWriteLockTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("spinoff-file-lock")
    @path = File.join(@dir, "app.db")
    db = Spinoff.sqlite(@path, journal_mode: "wal")
    db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL)")
    db.close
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
    db = Spinoff.sqlite(@path, busy_timeout: 5000, write_lock: :file, **options)
    @open << db
    db
  end

  def test_sqlite_takes_the_option_and_reuses_one_lock_per_path
    connect
    lock = Spinoff.file_write_lock(@path)
    assert_kind_of Spinoff::FileWriteLock, lock
    assert_same lock, Spinoff.file_write_lock(@path)
    refute_same lock, Spinoff.file_write_lock(File.join(@dir, "other.db"))
    assert_equal "#{@path}-writer", lock.lock_path
  end

  def test_lock_path_can_be_moved_off_the_database_directory
    elsewhere = File.join(@dir, "locks", "app.lock")
    FileUtils.mkdir_p(File.dirname(elsewhere))
    lock = Spinoff::FileWriteLock.new(@path, lock_path: elsewhere)
    lock.lock
    lock.unlock
    assert_path_exists elsewhere
    refute_path_exists "#{@path}-writer"
  end

  def test_an_empty_path_is_refused = assert_raises(ArgumentError) { Spinoff::FileWriteLock.new("") }

  def test_threads_of_one_process_take_turns
    # The first lock must not give each thread its own Mutex: they would all reach the
    # flock, which one handle cannot use to keep them apart, and deadlock.
    lock = Spinoff.file_write_lock(@path)
    inside = 0
    overlaps = 0
    guard = Mutex.new
    threads = 8.times.map do
      Thread.new do
        5.times do
          lock.lock
          guard.synchronize do
            overlaps += 1 if inside > 0
            inside += 1
          end
          sleep 0.002
          guard.synchronize { inside -= 1 }
          lock.unlock
        end
        true
      end
    end
    assert threads.all? { |t| !t.join(20).nil? }, "threads deadlocked on the write lock"
    assert_equal 0, overlaps, "two threads held the write lock at once"
  end

  def test_a_thread_locking_in_a_loop_does_not_starve_another
    # flock lets go of the GVL, so with a plain Mutex a thread that writes in a loop is back
    # asking for the lock before a woken waiter runs, and a checkpointer waits for ever.
    lock = Spinoff.file_write_lock(@path)
    looping = true
    rounds = 0
    loop_thread = Thread.new do
      while looping
        lock.lock
        rounds += 1
        lock.unlock
      end
    end
    sleep 0.05 until rounds > 100 # the loop has the lock warm
    waiter = Thread.new do
      lock.lock
      lock.unlock
      true
    end
    got = waiter.join(10)
    looping = false
    loop_thread.join(10)
    assert got, "a thread locking in a loop starved the waiter"
  end

  def test_threads_and_writes_together
    threads = 6.times.map do |n|
      Thread.new do
        db = Spinoff.sqlite(@path, busy_timeout: 5000, write_lock: :file)
        10.times { db.transaction(immediate: true) { db[:rows].insert(who: "t#{n}") } }
        db.close
        true
      end
    end
    assert threads.all? { |t| !t.join(30).nil? }, "writing threads deadlocked"
    assert_equal 60, connect[:rows].count
  end

  def test_unlock_without_the_lock_does_not_free_another_threads_write
    lock = Spinoff.file_write_lock(@path)
    lock.lock
    other = Thread.new { lock.unlock } # this thread never took it
    other.join(5)
    taker = Thread.new do
      lock.lock
      lock.unlock
      true
    end
    refute taker.join(0.5), "a stray unlock released the holder's lock"
    lock.unlock
    assert taker.join(5), "the lock was not released"
  end

  def test_processes_take_turns_instead_of_racing
    writers = 4
    per_writer = 25
    pids = writers.times.map do |n|
      fork do
        db = Spinoff.sqlite(@path, busy_timeout: 5000, write_lock: :file)
        per_writer.times { db.transaction(immediate: true) { db[:rows].insert(who: "w#{n}") } }
        db.close
        exit!(0)
      end
    end
    pids.each { |pid| Process.wait(pid) }
    assert_equal [0], $?.nil? ? [0] : [$?.exitstatus]

    db = connect
    assert_equal writers * per_writer, db[:rows].count
    writers.times { |n| assert_equal per_writer, db[:rows].where(who: "w#{n}").count }
  end

  def test_a_fork_does_not_inherit_the_parents_held_lock
    lock = Spinoff.file_write_lock(@path)
    lock.lock # the parent holds it while it forks
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      # The child must open its own handle, so it waits here rather than walking in.
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      lock.lock
      writer.write("#{Process.clock_gettime(Process::CLOCK_MONOTONIC) - took}")
      lock.unlock
      writer.close
      exit!(0)
    end
    writer.close
    sleep 0.3
    lock.unlock
    Process.wait(pid)
    waited = reader.read.to_f
    reader.close
    assert_equal 0, $?.exitstatus
    assert_operator waited, :>=, 0.2, "the child did not wait for the parent's lock"
  end

  def test_a_writer_that_dies_leaves_the_lock_free
    pid = fork do
      db = Spinoff.sqlite(@path, busy_timeout: 5000, write_lock: :file)
      db.run("BEGIN IMMEDIATE")
      db[:rows].insert(who: "gone")
      sleep 30
    end
    sleep 0.5
    Process.kill("KILL", pid)
    Process.wait(pid)

    db = connect
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    db.transaction(immediate: true) { db[:rows].insert(who: "after") }
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - waited
    assert_operator waited, :<, 5.0, "the dead writer's lock was not released"
    assert_equal 1, db[:rows].count # the killed transaction never committed
    assert_equal "after", db[:rows].get(:who)
  end

  def test_other_threads_keep_running_while_one_waits_for_the_lock
    lock = Spinoff.file_write_lock(@path)
    reader, writer = IO.pipe
    pid = fork do # another process holds the lock for a while
      reader.close
      other = Spinoff::FileWriteLock.new(@path)
      other.lock
      writer.write("held")
      writer.close
      sleep 0.6
      other.unlock
      exit!(0)
    end
    writer.close
    assert_equal "held", reader.read(4)

    ticks = 0
    ticking = Thread.new do
      loop do
        ticks += 1
        sleep 0.01
      end
    end
    waiter = Thread.new do
      lock.lock
      lock.unlock
    end
    waiter.join(5)
    ticking.kill
    Process.wait(pid)
    reader.close
    refute_predicate waiter, :alive?, "the waiting thread never got the lock"
    assert_operator ticks, :>, 5, "other threads stopped while one waited for the lock"
  end
end
