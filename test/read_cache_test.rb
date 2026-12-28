# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "timeout"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/read_cache"

module ReadCacheTests
  def count
    @cache.fetch("count") do
      @reads += 1
      @db[:rc_items].count
    end
  end

  def test_a_value_is_kept_until_anyone_commits
    assert_equal [0, 0], [count, count]
    assert_equal 1, @reads if quiet?
    @db[:rc_items].insert(n: 1)
    assert_equal 1, count
    @db[:rc_items].insert(n: 2)
    assert_equal 2, count
  end

  def test_nil_and_false_are_kept
    asked = 0
    @cache.pinned do
      2.times do
        assert_nil @cache.fetch("nil") {
          asked += 1
          nil
        }
      end
      2.times do
        assert_equal false, @cache.fetch("false") {
          asked += 1
          false
        }
      end
    end
    assert_equal 2, asked if quiet?
  end

  def test_a_value_read_during_a_commit_is_not_kept
    stale = @cache.fetch("count") do
      seen = @db[:rc_items].count
      @db[:rc_items].insert(n: 1)
      seen
    end
    assert_equal 0, stale
    assert_equal 1, count
  end

  def test_pinned_checks_the_version_once_and_only_for_its_thread
    @cache.pinned do |version|
      assert_equal 0, count
      @db[:rc_items].insert(n: 1)
      assert_equal 0, count, "the pinned version's value"
      assert_equal 1, Thread.new { count }.value
      assert_kind_of Integer, version
    end
    assert_equal 1, count
  end

  def test_pinned_can_nest_and_ends_with_an_error
    @cache.pinned do
      assert_raises(RuntimeError) { @cache.pinned { raise "no" } }
      count
    end
    @db[:rc_items].insert(n: 1)
    assert_equal 1, count
    assert_empty @cache.instance_variable_get(:@pins)
  end

  def test_the_oldest_makes_room
    small = Spinoff::ReadCache.new(entries: 2) { connect }
    small.pinned do
      %w[a b c].each { |key| small.fetch(key) { key } }
      assert_equal "b", small.fetch("b") { "again" } if quiet?
      assert_equal "again", small.fetch("a") { "again" }
    end
  end

  def test_threads_never_see_a_value_older_than_their_own_commit
    errors = Queue.new
    threads = Array.new(4) do |t|
      Thread.new do
        db = connect
        15.times do |i|
          db[:rc_items].insert(n: (t * 100) + i)
          mine = db[:rc_items].count
          got = @cache.fetch("count") { db[:rc_items].count }
          errors << [mine, got] if got < mine
        end
        db.close
      end
    end
    Timeout.timeout(60) { threads.each(&:join) }
    assert_empty errors.size.times.map { errors.pop }
    assert_equal 60, count
  end

  def test_it_needs_a_block_and_room
    assert_raises(ArgumentError) { Spinoff::ReadCache.new }
    assert_raises(ArgumentError) { Spinoff::ReadCache.new(entries: 0) { connect } }
  end
end

class SQLiteReadCacheTest < Minitest::Test
  include ReadCacheTests

  def setup
    @dir = Dir.mktmpdir("spinoff-rc")
    @reads = 0
    @db = connect
    @db.create_table(:rc_items) { |t| t.integer :n }
    @cache = Spinoff::ReadCache.new { connect }
  end

  def teardown
    @db.close
    FileUtils.remove_entry(@dir)
  end

  def connect = Spinoff.sqlite("#{@dir}/app.sqlite3", journal_mode: "wal", busy_timeout: 5000)
  def quiet? = true

  def test_a_forked_process_starts_empty
    @cache.pinned do
      @cache.fetch("who") { "parent" }
      pid = fork { exit!(@cache.fetch("who") { "child" } == "child" ? 0 : 1) }
      assert Process.wait2(pid)[1].success?
      assert_equal "parent", @cache.fetch("who") { "again" }
    end
  end
end

class PostgresReadCacheTest < Minitest::Test
  include ReadCacheTests

  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    @reads = 0
    @db = connect
    @db.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS rc_items")
    @db.create_table(:rc_items) { |t| t.integer :n }
    @cache = Spinoff::ReadCache.new { connect }
  end

  def teardown
    return if @db.nil?

    @db.drop_table(:rc_items)
    @db.close
  end

  def connect = Spinoff.postgres(@url)
  def quiet? = false # the server may commit something of its own at any time
end
