# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# The per-connection statement cache keeps at most statement_cache_size statements, least
# recently used first, and never finalizes one a running query is still stepping.
# probe/statement_cache.rb checks the same on the native drivers.
module StatementCacheChecks
  CacheObserver = Struct.new(:caches) do
    def hello(_host, _capabilities) = nil
    def query_start(_statement, _operation, cache, _source) = caches << cache
    def query_finish(_rows, _outcome) = nil
    def phase_start(_name) = nil
    def phase_finish(_outcome) = nil
    def transaction_start(_depth, _source) = nil
    def transaction_finish(_outcome) = nil
  end

  # Distinct SQL text for each n, the way an app that writes ids into its SQL makes them.
  def sql_for(n) = "SELECT #{n} AS n"

  def closes
    @closes ||= []
  end

  # Records each statement the connection finalizes.
  def track_closes(db)
    log = closes
    conn = db.connection
    conn.define_singleton_method(:prepare) do |sql|
      st = super(sql)
      st.define_singleton_method(:close) do
        log << sql
        super()
      end
      st
    end
  end

  def test_default_cap
    assert_equal 256, Spinoff::Database::STATEMENT_CACHE_SIZE
    assert_equal 256, @db.statement_cache_size
  end

  def test_distinct_sql_past_the_cap_stays_at_the_cap
    @db.statement_cache_size = 8
    track_closes(@db)
    100.times { |n| assert_equal n, @db.single_value(sql_for(n), []) }
    assert_equal 8, @db.cached_statement_count
    assert_equal 92, closes.length
    assert_equal sql_for(0), closes.first
  end

  def test_a_hit_moves_the_statement_to_the_recent_end
    @db.statement_cache_size = 3
    obs = CacheObserver.new([])
    @db.observer = obs
    @db.single_value(sql_for(1), [])
    @db.single_value(sql_for(2), [])
    @db.single_value(sql_for(3), [])
    @db.single_value(sql_for(1), []) # hit: 2 is now the oldest
    @db.single_value(sql_for(4), []) # evicts 2
    @db.single_value(sql_for(1), [])
    @db.single_value(sql_for(2), [])
    assert_equal %w[miss miss miss hit miss hit miss], obs.caches
    assert_equal 3, @db.cached_statement_count
  end

  def test_a_leased_statement_survives_eviction
    @db.statement_cache_size = 4
    track_closes(@db)
    outer = "SELECT #{(1..5).map { |i| "#{i} AS c#{i}" }.join(", ")}"
    ids = "SELECT n FROM nums ORDER BY n"
    seen = []
    @db.each_row(ids, []) do |row|
      seen << row["n"]
      10.times { |i| @db.single_value(sql_for(row["n"] * 100 + i), []) }
      assert_equal [1, 2, 3, 4, 5], @db.fetch_values(outer, []).first
    end
    assert_equal [1, 2, 3], seen
    refute_includes closes, ids
    assert_equal 4, @db.cached_statement_count

    obs = CacheObserver.new([])
    @db.observer = obs
    @db.each_row(ids, []) { |_row| nil }
    assert_equal ["hit"], obs.caches
  end

  def test_every_cached_statement_leased_lets_the_cache_pass_the_cap_until_release
    @db.statement_cache_size = 1
    @db.each_row("SELECT n FROM nums WHERE n = 1", []) do
      @db.each_row("SELECT n FROM nums WHERE n = 2", []) do
        assert_equal 2, @db.cached_statement_count
      end
    end
    assert_equal 1, @db.cached_statement_count
  end

  def test_lowering_the_cap_finalizes_the_oldest
    track_closes(@db)
    5.times { |n| @db.single_value(sql_for(n), []) }
    @db.statement_cache_size = 2
    assert_equal 2, @db.cached_statement_count
    assert_equal [sql_for(0), sql_for(1), sql_for(2)], closes
  end

  def test_cap_must_be_a_positive_integer
    [0, -1, nil, "8", 1.5].each do |bad|
      assert_raises(ArgumentError) { @db.statement_cache_size = bad }
    end
    assert_equal 256, @db.statement_cache_size
  end
end

class SQLiteStatementCacheTest < Minitest::Test
  include StatementCacheChecks

  def setup
    @dir = Dir.mktmpdir("spinoff-cache")
    @db = Spinoff.sqlite(File.join(@dir, "cache.db"))
    @db.run("CREATE TABLE nums (n INTEGER PRIMARY KEY)")
    @db.write("INSERT INTO nums (n) VALUES (1), (2), (3)", [])
  end

  def teardown
    @db.close
    FileUtils.remove_entry(@dir)
  end

  def test_sqlite_takes_the_cap_as_an_option
    db = Spinoff.sqlite(File.join(@dir, "small.db"), statement_cache_size: 2)
    assert_equal 2, db.statement_cache_size
    5.times { |n| db.single_value(sql_for(n), []) }
    assert_equal 2, db.cached_statement_count
    db.close
    assert_raises(ArgumentError) { Spinoff.sqlite(File.join(@dir, "bad.db"), statement_cache_size: 0) }
    refute File.exist?(File.join(@dir, "bad.db"))
  end
end

class PostgresStatementCacheTest < Minitest::Test
  include StatementCacheChecks

  def setup
    url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if url.empty?
    require_relative "../lib/spinoff/postgres"
    @db = Spinoff.postgres(url)
    @db.run("SET client_min_messages TO warning")
    @db.run("DROP TABLE IF EXISTS nums")
    @db.run("CREATE TABLE nums (n integer PRIMARY KEY)")
    @db.write("INSERT INTO nums (n) VALUES (1), (2), (3)", [])
  end

  def teardown
    return if @db.nil?
    @db.run("DROP TABLE IF EXISTS nums")
    @db.close
  end

  def test_postgres_takes_the_cap_and_deallocates_evicted_statements
    db = Spinoff.postgres(ENV["SPINOFF_PG_URL"], statement_cache_size: 2)
    5.times { |n| db.single_value(sql_for(n), []) }
    assert_equal 2, db.cached_statement_count
    # The count query is prepared too, and evicts sql_for(3) before it runs.
    assert_equal 2, db.single_value("SELECT count(*) FROM pg_prepared_statements", [])
    db.close
  end
end
