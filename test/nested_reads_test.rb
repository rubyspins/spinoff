require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# A query run from inside another query's row callback, with the same SQL text, gets a
# statement of its own: the cached one stays with the outer cursor until it finishes.
# Before 0.8.4 the nested query reset the shared statement, so the outer loop started
# over (ids 1, 1, 2) and a lookup repeated on every row never finished.
# probe/nested_reads.rb checks the same on the native drivers.
class NestedReadsTest < Minitest::Test
  IDS = "SELECT id FROM items ORDER BY id"
  BY_ID = "SELECT name FROM items WHERE id = ?"

  def setup
    @dir = Dir.mktmpdir("spinoff-nested")
    @path = File.join(@dir, "nested.db")
    @db = Spinoff.sqlite(@path, journal_mode: "wal")
    @db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
    @db.write("INSERT INTO items (name) VALUES (?), (?)", %w[Pen Pad])
  end

  # Every row callback counts a step: the bug restarted the outer cursor forever.
  def step!
    @steps = (@steps || 0) + 1
    flunk "more than 100 rows: a nested query reset the outer cursor" if @steps > 100
  end

  def teardown
    @db.close unless @closed
    FileUtils.remove_entry(@dir)
  end

  def ids(db = @db)
    out = []
    db.each_row(IDS, []) do |row|
      step!
      out << row["id"]
    end
    out
  end

  def test_outer_rows_arrive_once_each_around_the_same_query
    outer = []
    inner = []
    @db.each_row(IDS, []) do |row|
      step!
      outer << row["id"]
      inner << ids
    end
    assert_equal [1, 2], outer
    assert_equal [[1, 2], [1, 2]], inner
  end

  def test_two_nested_levels
    seen = []
    @db.each_row(IDS, []) do |a|
      step!
      @db.each_row(IDS, []) do |b|
        step!
        @db.each_values(IDS, []) do |c|
          step!
          seen << [a["id"], b["id"], c[0]]
        end
      end
    end
    assert_equal [1, 2].product([1, 2], [1, 2]), seen
    assert_equal [1, 2], ids
  end

  def test_mutating_the_callers_sql_does_not_strand_a_lease
    %i[each_values each_row].each do |method|
      sql = IDS.dup
      @db.public_send(method, sql, []) do
        sql << " "
        break
      end
      assert_equal 1, @db.single_value(IDS, [])
    end
    # teardown closes the database and would raise if a lease remained.
  end

  def test_nested_query_with_different_binds
    names = []
    @db.each_row(BY_ID, [1]) do |outer|
      step!
      @db.each_row(BY_ID, [2]) do |inner|
        step!
        names << [outer["name"], inner["name"]]
      end
      names << @db.single_value(BY_ID, [1])
    end
    assert_equal [%w[Pen Pad], "Pen"], names
    assert_equal "Pad", @db.single_value(BY_ID, [2])
  end

  def test_break_out_of_inner_and_outer_loops
    outer = []
    @db.each_row(IDS, []) do |row|
      step!
      outer << row["id"]
      @db.each_row(IDS, []) do |_|
        step!
        break
      end
    end
    assert_equal [1, 2], outer
    @db.each_row(IDS, []) do |_|
      step!
      break
    end
    assert_equal [1, 2], ids
  end

  def test_a_raising_inner_callback_leaves_both_statements_usable
    outer = []
    @db.each_row(IDS, []) do |row|
      step!
      outer << row["id"]
      assert_raises(RuntimeError) do
        @db.each_row(IDS, []) do |_|
          step!
          raise "inner"
        end
      end
    end
    assert_equal [1, 2], outer
    assert_raises(RuntimeError) do
      @db.each_row(IDS, []) do |_|
        step!
        raise "outer"
      end
    end
    assert_equal [1, 2], ids
  end

  def test_scalar_reads_writes_and_datasets_inside_the_same_query
    items = @db[:items]
    counts = []
    firsts = []
    each_ids = []
    changed = []
    items.order(:id).each do |row|
      step!
      counts << items.count
      firsts << items.order(:id).first["id"]
      items.order(:id).each do |r|
        step!
        each_ids << r["id"]
      end
      changed << items.where(id: row["id"]).update(name: "#{row["name"]}!")
    end
    assert_equal [2, 2], counts
    assert_equal [1, 1], firsts
    assert_equal [1, 2, 1, 2], each_ids
    assert_equal [1, 1], changed
    assert_equal ["Pen!", "Pad!"], items.order(:id).select_map(:name)
  end

  def test_a_bind_SQLite_refuses_raises_and_releases_the_statement
    error = assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT ?", [1, 2]) }
    assert_equal "column index out of range", error.message
    outer = []
    @db.each_row(IDS, []) do |row|
      step!
      outer << row["id"]
      assert_raises(Spinoff::SQLiteError) { @db.each_row(IDS, [1]) { |_| step! } }
    end
    assert_equal [1, 2], outer
    assert_equal 7, @db.single_value("SELECT ?", [7])
  end

  def test_close_is_refused_inside_a_running_query
    outer = []
    @db.each_row(IDS, []) do |row|
      step!
      outer << row["id"]
      error = assert_raises(Spinoff::SQLiteError) { @db.close }
      assert_equal "close called while a query is running", error.message
    end
    assert_equal [1, 2], outer
    assert_equal [1, 2], ids
    @db.close
    @closed = true
  end

  def test_the_next_write_and_a_checkpoint_complete_after_nesting
    @db.each_row(IDS, []) do |_|
      step!
      ids
    end
    other = Spinoff.sqlite(@path, busy_timeout: 0)
    begin
      assert_equal 1, other.write("INSERT INTO items (name) VALUES (?)", ["Ink"])
      busy = nil
      @db.each_values("PRAGMA wal_checkpoint(TRUNCATE)", []) { |row| busy = row[0] }
      assert_equal 0, busy, "no statement of ours holds a snapshot"
      assert_equal [1, 2, 3], ids
    ensure
      other.close
    end
    @db.close
    @closed = true
  end

  # Temporary statements, counted on a stand-in connection.
  class Statement
    attr_reader :closed

    def initialize(conn)
      @conn = conn
      @rows = 0
      @closed = false
    end

    def reset = @rows = 0
    def bind_int(_i, _value) = @conn.fail_bind ? raise(ArgumentError, "bad bind") : self
    def step = (@rows += 1) <= 2
    def column_count = 1
    def column_name(_i) = "id"
    def column_type(_i) = Spinoff::SQLite::INTEGER
    def int(_i) = @rows

    def close
      @closed = true
      @conn.open -= 1
    end
  end

  class Connection
    attr_accessor :open, :fail_bind
    attr_reader :prepared

    def initialize
      @open = 0
      @prepared = []
      @fail_bind = false
    end

    def prepare(_sql)
      @open += 1
      @prepared << Statement.new(self)
      @prepared.last
    end

    def changes = 0
  end

  def test_temporary_statements_are_finalized_and_the_cached_one_kept
    conn = Connection.new
    db = Spinoff::Database.new(conn)
    outer = []
    db.each_row("q", []) do |row|
      step!
      outer << row["id"]
      db.each_row("q", []) { |_| nil }
      db.each_row("q", []) { |_| break }
      assert_raises(RuntimeError) { db.each_row("q", []) { |_| raise "inner" } }
    end
    assert_equal [1, 2], outer
    assert_equal 7, conn.prepared.length # the cached one and three temporaries per row
    assert_equal 1, conn.open, "only the cached statement is still prepared"
    refute conn.prepared.first.closed
    db.each_row("q", []) { |_| nil }
    assert_equal 7, conn.prepared.length, "the cached statement is reused once released"
  end

  def test_a_bind_error_releases_the_lease
    conn = Connection.new
    db = Spinoff::Database.new(conn)
    conn.fail_bind = true
    assert_raises(ArgumentError) { db.each_row("q", [1]) { |_| nil } }
    conn.fail_bind = false
    outer = []
    db.each_row("q", []) do |row|
      step!
      outer << row["id"]
      conn.fail_bind = true
      assert_raises(ArgumentError) { db.single_value("q", [1]) } # a temporary: closed
      conn.fail_bind = false
    end
    assert_equal [1, 2], outer
    assert_equal 1, conn.open
    assert_equal 3, conn.prepared.length, "one temporary per row: the cached statement stayed cached after its bind error"
  end
end
