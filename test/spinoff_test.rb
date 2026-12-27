require "minitest/autorun"
require_relative "../lib/spinoff"

class SpinoffTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price INTEGER, weight REAL, status TEXT)")
    @items = @db[:items]
    @items.insert(name: "Pen", price: 120, weight: 0.5, status: "active")
    @items.insert(name: "Pad", price: nil, weight: 1.0, status: "gone")
    @items.insert(name: "Ink", price: 300, weight: nil, status: "active")
  end

  def test_rows_keep_sqlite_types
    assert_equal({"id" => 1, "name" => "Pen", "price" => 120, "weight" => 0.5, "status" => "active"}, @items.where(id: 1).first)
    assert_nil @items.where(id: 9).first
  end

  def test_where_forms
    assert_equal [1, 3], @items.where(status: "active").order(:id).all.map { |r| r["id"] }
    assert_equal [2], @items.where(price: nil).all.map { |r| r["id"] }
    assert_equal [1, 2], @items.where(id: [1, 2, 99]).order(:id).all.map { |r| r["id"] }
    assert_equal [3], @items.where("price > ?", 200).all.map { |r| r["id"] }
  end

  def test_exclude_negates_the_whole_hash
    assert_equal [2, 3], @items.exclude(name: "Pen", status: "active").order(:id).all.map { |r| r["id"] }
  end

  def test_datasets_are_immutable
    base = @items.where(status: "active")
    base.order(Spinoff.desc(:id)).limit(1)
    assert_equal 2, base.count
    assert_equal 3, @items.order(Spinoff.desc(:id)).get(:id)
  end

  def test_limit_offset_and_sql
    assert_equal [2], @items.order(:id).limit(1, 1).select(:id).all.map { |r| r["id"] }
    assert_equal %(SELECT "name" FROM "items" WHERE ("name" = 'O''Neil') ORDER BY "id" DESC LIMIT 2),
                 @items.where(name: "O'Neil").select(:name).order(Spinoff.desc(:id)).limit(2).sql
  end

  def test_writes
    assert_equal 2, @items.where(status: "active").update(price: 1)
    assert_equal [1, 1], @items.where(status: "active").all.map { |r| r["price"] }
    assert_equal 1, @items.where(id: 2).delete
    assert_equal 2, @items.count
    assert @items.where(id: 2).empty?
  end

  def test_transaction_rolls_back_on_error
    assert_raises(ArgumentError) do
      @db.transaction do
        @items.insert(name: "temp")
        raise ArgumentError
      end
    end
    assert_equal 3, @items.count
  end

  def test_sqlite_errors
    error = assert_raises(Spinoff::SQLiteError) { @items.where("nope = ?", 1).all }
    assert_equal "no such column: nope", error.message
  end

  def test_where_ranges
    assert_equal [1, 3], ids(@items.where(price: 100..300))
    assert_equal [1], ids(@items.where(price: 100...300))
    assert_equal [3], ids(@items.where(price: 200..))
    assert_equal [1], ids(@items.where(price: ..200))
    assert_equal [1], ids(@items.where(price: ...300))
    assert_equal [3], ids(@items.exclude(price: 0..200)) # NULL price matches neither, as in SQL
    assert_equal %(SELECT * FROM "items" WHERE ("price" BETWEEN 1 AND 5) AND ("price" >= 1 AND "price" < 5)),
                 @items.where(price: 1..5).where(price: 1...5).sql
  end

  def test_reverse_order_map_and_select_map
    assert_equal [3, 2, 1], @items.reverse_order(:id).select_map(:id)
    assert_equal %w[gone active active], @items.reverse_order(:status, :id).select_map(:status)
    assert_equal %w[Pen Ink], @items.where(status: "active").order(:id).map { |r| r["name"] }
    assert_equal [], @items.where(id: 99).select_map(:name)
  end

  def test_literal_values_in_insert_and_update
    id = @items.insert(name: Spinoff.lit("upper(?)", "pen"), price: Spinoff.lit("? * 2", 50))
    assert_equal({"name" => "PEN", "price" => 100}, @items.where(id: id).select(:name, :price).first)
    @items.where(id: [1, 2]).update(price: Spinoff.lit("coalesce(\"price\", ?) + ?", 0, 1), status: "x")
    assert_equal [121, 1], @items.where(id: [1, 2]).order(:id).select_map(:price)
    assert_equal 2, @items.where(status: "x").count
  end

  def test_insert_conflict_do_nothing
    @db.run("CREATE UNIQUE INDEX items_name ON items (name)")
    assert_nil @items.insert_conflict.insert(name: "Pen", price: 1)
    assert_equal 4, @items.insert_conflict.insert(name: "Nib", price: 1)
    assert_equal 120, @items.where(name: "Pen").get(:price)
    assert_raises(Spinoff::SQLiteError) { @items.insert(name: "Pen") }
  end

  def test_insert_conflict_update_with_guard
    @db.run("CREATE UNIQUE INDEX items_name ON items (name)")
    newer = @items.insert_conflict(target: [:name], update: {price: Spinoff.excluded(:price), status: "upd"},
                                   update_where: Spinoff.lit("excluded.\"price\" > coalesce(\"items\".\"price\", ?)", 0))
    newer.insert(name: "Pen", price: 500, status: "new")
    newer.insert(name: "Ink", price: 1, status: "new") # guard fails: 1 < 300
    newer.insert(name: "Cap", price: 7, status: "new")
    assert_equal [[500, "upd"], [300, "active"], [7, "new"]],
                 %w[Pen Ink Cap].map { |n| r = @items.where(name: n).first; [r["price"], r["status"]] }
    assert_raises(ArgumentError) { @items.insert_conflict(update: {price: 1}) }
  end

  # A binary String (a Rack path segment) is bound as TEXT, so it matches text written by code.
  def test_binary_strings_bind_as_text
    @items.insert(name: "Nib".b, status: "active".b)
    assert_equal 1, @items.where(name: "Nib").count
    assert_equal 1, @items.where(name: "Nib".b, status: "active").count
    assert_equal "text", @db[:items].where(name: "Nib").get(Spinoff.function(:typeof, :name))
  end

  def test_text_keeps_its_nul_bytes
    @items.insert(name: "a\0b")
    assert_equal "a\0b", @items.where(name: "a\0b").get(:name)
    assert_equal [[3, "text"]], @items.where(name: "a\0b").select_rows(Spinoff.lit("octet_length(name)"), Spinoff.lit("typeof(name)"))
  end

  def test_the_last_of_two_columns_with_one_name_is_kept
    assert_equal [{ "n" => 2, "m" => 3 }], @db.fetch_all("SELECT 1 AS n, 2 AS n, 3 AS m")
    seen = []
    @db.each_row("SELECT 1 AS n, 2 AS n, 3 AS m", []) { |row| seen << row.to_h }
    assert_equal [{ "n" => 2, "m" => 3 }], seen
  end

  private

  def ids(dataset) = dataset.order(:id).all.map { |r| r["id"] }
end
