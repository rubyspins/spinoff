require "minitest/autorun"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/connections"

class PostgresConnectionsTest < Minitest::Test
  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    @store = Spinoff::Connections.new(@url) { |url| Spinoff.postgres(url) }
    @store.db.run("DROP TABLE IF EXISTS pg_cn_counts")
    @store.db.run("CREATE TABLE pg_cn_counts (n integer NOT NULL)")
    @store.db.run("INSERT INTO pg_cn_counts VALUES (0)")
  end

  def teardown
    return if @store.nil?

    @store.db.run("DROP TABLE IF EXISTS pg_cn_counts")
    @store.close
  end

  def test_a_thread_writes_on_its_own_connection
    mine = @store.db
    assert_same mine, @store.write { @store.db }
    refute_same mine, Thread.new { @store.write { @store.db } }.value
  end

  # Each looks and then writes, so without turns some would count from the same number.
  def test_writers_that_give_the_same_name_take_turns
    threads = Array.new(4) do
      Thread.new do
        10.times do
          @store.write("count") do
            n = @store.db.single_value("SELECT n FROM pg_cn_counts", []).to_i
            @store.db.run("UPDATE pg_cn_counts SET n = #{n + 1}")
          end
        end
        @store.close
      end
    end
    threads.each(&:join)
    assert_equal 40, @store.db.single_value("SELECT n FROM pg_cn_counts", []).to_i
  end
end
