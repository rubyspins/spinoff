# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/data_version"

# What a cache relies on: the version moves with each commit it could miss, and not otherwise.
module DataVersionTests
  def test_it_changes_when_another_connection_commits
    before = @data.version
    assert_kind_of Integer, before
    @writer[:dv_items].insert(n: 1)
    after = @data.version
    refute_equal before, after
    @writer[:dv_items].count
    assert_equal after, @data.version, "a read changes nothing" if quiet?

    @writer.transaction do
      @writer[:dv_items].insert(n: 2)
      seen = @data.version
      count = connect.then { |db| db[:dv_items].count.tap { db.close } }
      assert_equal 1, count, "not committed yet"
      @committed_after = seen
    end
    refute_equal @committed_after, @data.version
  end

  def test_threads_share_a_connection_and_a_fork_opens_its_own
    @data.version
    8.times.map { Thread.new { 20.times { @data.version } } }.each(&:join)
    assert_equal 1, @opened
    reader, writer = IO.pipe
    pid = fork do
      first = @data.version
      connect.then do |db|
        db[:dv_items].insert(n: 3)
        db.close
      end
      writer.write([@opened, first == @data.version].inspect)
      writer.close
      exit!(0)
    end
    writer.close
    assert_equal "[2, false]", reader.read
    Process.wait(pid)
    assert_kind_of Integer, @data.version
    assert_equal 1, @opened, "the parent keeps its connection"
  end

  def test_it_needs_a_block = assert_raises(ArgumentError) { Spinoff::DataVersion.new }

  def counting
    @opened = 0
    Spinoff::DataVersion.new do
      @opened += 1
      connect
    end
  end
end

class SQLiteDataVersionTest < Minitest::Test
  include DataVersionTests

  def setup
    @dir = Dir.mktmpdir("spinoff-dv")
    @writer = connect
    @writer.create_table(:dv_items) { |t| t.integer :n }
    @data = counting
  end

  def teardown
    @writer.close
    FileUtils.remove_entry(@dir)
  end

  def connect = Spinoff.sqlite("#{@dir}/app.sqlite3", journal_mode: "wal", busy_timeout: 2000)
  def quiet? = true
end

class PostgresDataVersionTest < Minitest::Test
  include DataVersionTests

  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    @writer = connect
    @writer.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS dv_items")
    @writer.create_table(:dv_items) { |t| t.integer :n }
    @data = counting
  end

  def teardown
    return if @writer.nil?

    @writer.drop_table(:dv_items)
    @writer.close
  end

  def connect = Spinoff.postgres(@url)
  def quiet? = false # the server may commit something of its own at any time
end
