require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "timeout"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/connections"

class ConnectionsTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("spinoff-connections")
    @path = File.join(@dir, "app.db")
    @opened = Queue.new
    @store = Spinoff::Connections.new(@path) do |path, write_lock|
      @opened << write_lock
      Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", busy_timeout: 5000, write_lock:)
    end
    @store.db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL UNIQUE)")
  end

  def teardown
    @store.close
    Spinoff::FILE_WRITE_LOCKS.clear
    FileUtils.remove_entry(@dir)
  end

  def add(who) = @store.db[:rows].insert(who:)
  def names = @store.db[:rows].order(:who).select_map(:who)

  def test_each_thread_keeps_a_connection_of_its_own
    mine = @store.db
    assert_same mine, @store.db
    theirs = Thread.new { [@store.db, @store.db] }.value
    assert_same theirs[0], theirs[1]
    refute_same mine, theirs[0]
  end

  def test_db_is_the_writing_connection_only_within_write
    mine = @store.db
    writing = @store.write do
      add("a")
      @store.db
    end
    refute_same mine, writing
    assert_same mine, @store.db
    assert_equal ["a"], names
    assert_raises(RuntimeError) do
      @store.write do
        add("b")
        raise "no"
      end
    end
    assert_same mine, @store.db
    assert_equal ["a"], names
  end

  def test_other_threads_do_not_see_a_write_before_it_is_committed
    seen = @store.write do
      add("a")
      Thread.new { names }.value
    end
    assert_equal [], seen
    assert_equal ["a"], names
  end

  def test_a_write_inside_another_joins_it
    @store.write do
      add("outer")
      assert_raises(RuntimeError) do
        @store.write do
          add("inner")
          raise "undo"
        end
      end
      @store.write { add("kept") }
    end
    assert_equal %w[kept outer], names
  end

  def test_connections_of_ended_threads_are_closed
    gone = Array.new(3) { Thread.new { @store.db }.value }
    Thread.new { @store.db }.join
    gone.first(2).each { |db| assert_raises(StandardError) { db.single_value("SELECT 1", []) } }
  end

  def test_only_the_writing_connection_goes_without_the_lock
    @store.write { add("a") }
    Thread.new { @store.db }.join
    assert_equal [:file, nil, :file], Array.new(3) { @opened.pop }
  end

  def test_threads_and_processes_lose_nothing
    @store.close
    pids = Array.new(3) do |p|
      fork do
        4.times.map { |t| Thread.new { 20.times { |i| @store.write { add("#{p}-#{t}-#{i}") } } } }.each(&:join)
        exit!(0)
      rescue StandardError => e
        warn e.full_message
        exit!(1)
      end
    end
    Timeout.timeout(60) { pids.each { |pid| assert Process.wait2(pid)[1].success? } }
    assert_equal 240, @store.db[:rows].count
  end
end
