require "minitest/autorun"
require "tmpdir"
require_relative "../lib/spinoff"

# What an app moved from Sequel relies on: transactions, constraint errors, times, subqueries.
class AppParityTest < Minitest::Test
  class Halt < Exception; end # rubocop:disable Lint/InheritException

  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("PRAGMA foreign_keys = ON")
    @db.run("CREATE TABLE shelves (id INTEGER PRIMARY KEY, slug TEXT NOT NULL UNIQUE, at TEXT)")
    @db.run("CREATE TABLE goods (id INTEGER PRIMARY KEY, shelf_id INTEGER NOT NULL REFERENCES shelves, " \
            "name TEXT, qty INTEGER CHECK (qty >= 0))")
    @shelves = @db[:shelves]
    @goods = @db[:goods]
  end

  def test_anything_raised_rolls_back
    assert_raises(Halt) do
      @db.transaction do
        @shelves.insert(slug: "a")
        raise Halt
      end
    end
    assert_equal 0, @shelves.count
    @db.transaction { @shelves.insert(slug: "b") } # the connection is usable again
    assert_equal 1, @shelves.count
  end

  def test_leaving_the_block_early_closes_the_transaction
    assert_equal(:left, @db.transaction(immediate: true) do
      @shelves.insert(slug: "a")
      next :left
    end)
    assert_equal :returned, insert_and_return
    @db.transaction { @shelves.insert(slug: "c") }
    assert_equal 3, @shelves.count
  end

  def insert_and_return
    @db.transaction do
      @shelves.insert(slug: "b")
      return :returned
    end
  end

  def test_a_nested_transaction_is_a_savepoint
    @db.transaction do
      @shelves.insert(slug: "outer")
      assert_raises(RuntimeError) do
        @db.transaction do
          @shelves.insert(slug: "inner")
          raise "no"
        end
      end
      @db.transaction { @shelves.insert(slug: "kept") }
    end
    assert_equal %w[outer kept], @shelves.order(:id).select_map(:slug)
    assert_equal 7, @db.transaction(rollback: true) {
      @shelves.delete
      7
    }
    assert_equal 2, @shelves.count
  end

  def test_constraint_errors_have_classes
    id = @shelves.insert(slug: "a")
    error = assert_raises(Spinoff::UniqueConstraintViolation) { @shelves.insert(slug: "a") }
    assert_equal "UNIQUE constraint failed: shelves.slug", error.message
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { @goods.insert(shelf_id: 99) }
    assert_raises(Spinoff::NotNullConstraintViolation) { @shelves.insert(at: "x") }
    assert_raises(Spinoff::CheckConstraintViolation) { @goods.insert(shelf_id: id, qty: -1) }
    assert_kind_of Spinoff::SQLiteError, error
  end

  def test_times_are_stored_in_utc_and_compare_in_order
    at = Time.new(2026, 12, 10, 12, 0, 0.5, "+02:00")
    @shelves.insert(slug: "a", at:)
    assert_equal "2026-12-10 10:00:00.500000", @shelves.get(:at)
    assert_equal at, Spinoff.time(@shelves.get(:at))
    assert Spinoff.time(@shelves.get(:at)).utc?
    assert_equal 1, @shelves.where(at: (at - 1)..).count
    assert_equal 0, @shelves.where("\"at\" > ?", at).count
    assert_equal Time.utc(2026, 1, 2, 3, 4, 5), Spinoff.time("2026-01-02 03:04:05")
    assert_nil Spinoff.time(nil)
    assert_raises(ArgumentError) { Spinoff.time("soon") }
    assert_equal "'2026-12-10 10:00:00.500000'", Spinoff.literal(at)
  end

  def test_subquery_first_with_conditions_and_groups
    a = @shelves.insert(slug: "a")
    b = @shelves.insert(slug: "b")
    @goods.insert(shelf_id: a, name: "pen", qty: 1)
    @goods.insert(shelf_id: a, name: "ink", qty: 0)
    @goods.insert(shelf_id: b, name: "pad", qty: 5)
    stocked = @goods.where("qty > ?", 2).select(:shelf_id)
    assert_equal ["b"], @shelves.where(id: stocked).select_map(:slug)
    assert_equal ["a"], @shelves.exclude(id: stocked).where(slug: "a").select_map(:slug)
    assert_equal a, @shelves.first(slug: "a")["id"]
    assert_nil @shelves.first(slug: "z")
    assert_equal [], @shelves.where(id: []).all
    assert_equal %w[pen ink], @goods.order(:id).to_hash_groups(:shelf_id)[a].map { |g| g["name"] }
    assert_equal "b", @shelves.as_hash(:id)[b]["slug"]
  end

  def test_readonly_and_close
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.db")
      assert_raises(Spinoff::SQLiteError) { Spinoff.sqlite(path, readonly: true) }
      writer = Spinoff.sqlite(path)
      writer.run("CREATE TABLE t (a INTEGER)")
      writer[:t].insert(a: 1)
      reader = Spinoff.sqlite(path, readonly: true)
      assert_equal 1, reader[:t].count
      assert_raises(Spinoff::SQLiteError) { reader[:t].insert(a: 2) }
      reader.close
      writer.close
    end
  end

  def test_a_row_block_that_raises_releases_its_statement
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite(File.join(dir, "a.db"))
      db.run("PRAGMA journal_mode = WAL; CREATE TABLE t (a INTEGER)")
      3.times { |i| db[:t].insert(a: i) }
      assert_raises(Halt) { db[:t].each { raise Halt } }
      other = Spinoff.sqlite(File.join(dir, "a.db"))
      other[:t].insert(a: 9)
      db[:t].insert(a: 10) # "database is locked" while a stale snapshot is held
      assert_equal 5, db[:t].count
    end
  end
end
