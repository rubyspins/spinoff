# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff"

class ReturningTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run(
      "CREATE TABLE items (" \
      "id INTEGER PRIMARY KEY AUTOINCREMENT, " \
      "name TEXT NOT NULL UNIQUE, " \
      "price INTEGER, " \
      "weight REAL, " \
      "status TEXT NOT NULL DEFAULT 'draft', " \
      "raw BLOB)"
    )
    @items = @db[:items]
  end

  def teardown
    @db.close
  end

  def test_insert_returning_all_and_selected_columns
    rows = @items.returning.insert(name: "Pen", price: 120, weight: 0.5)
    assert_equal [{ "id" => 1, "name" => "Pen", "price" => 120, "weight" => 0.5, "status" => "draft", "raw" => nil }], rows

    rows = @items.returning(:id, :name).insert(name: "Ink", price: 300)
    assert_equal [{ "id" => 2, "name" => "Ink" }], rows

    # Original dataset stays immutable and keeps returning rowid.
    id = @items.insert(name: "Pad", price: nil)
    assert_equal 3, id
  end

  def test_returning_replaces_earlier_returning_and_supports_aliases_and_functions
    ds = @items.returning(:id).returning(Spinoff.as(:id, :item_id), Spinoff.as(Spinoff.function(:upper, :name), :upper_name))
    assert_equal [{ "item_id" => 1, "upper_name" => "PEN" }], ds.insert(name: "Pen", price: 100)

    # Qualified column name works too.
    assert_equal [{ "id" => 2 }], @items.returning(Spinoff.qualify(:items, :id)).insert(name: "Ink", price: 200)
  end

  def test_returning_rejects_nil_and_sql_literals
    assert_raises(ArgumentError) { @items.returning(nil) }
    assert_raises(ArgumentError) { @items.returning(:id, nil) }
    assert_raises(ArgumentError) { @items.returning(Spinoff.lit("1")) }
  end

  def test_upsert_returning_gives_actual_row_id_instead_of_stale_last_insert_rowid
    id1 = @items.insert(name: "Pen", price: 100)
    id2 = @items.insert(name: "Ink", price: 200)
    assert_equal [1, 2], [id1, id2]

    # Updating id1 via upsert while last_insert_rowid is still id2.
    upsert = @items.insert_conflict(
      target: [:name],
      update: { price: Spinoff.excluded(:price), status: "updated" },
      update_where: Spinoff.lit("excluded.\"price\" > coalesce(\"items\".\"price\", ?)", 0)
    )
    assert_equal [{ "id" => id1, "price" => 500, "status" => "updated" }],
                 upsert.returning(:id, :price, :status).insert(name: "Pen", price: 500)

    # Guarded update that skips returns [].
    assert_equal [], upsert.returning(:id, :price).insert(name: "Ink", price: 1)
    assert_equal 200, @items.where(id: id2).get(:price)

    # DO NOTHING on conflict returns [], and inserts cleanly on new key.
    assert_equal [], @items.insert_conflict.returning(:id, :name).insert(name: "Pen", price: 1)
    nib_rows = @items.insert_conflict.returning(:id, :name).insert(name: "Nib", price: 50)
    assert_equal 1, nib_rows.length
    assert_equal "Nib", nib_rows[0]["name"]
    assert_operator nib_rows[0]["id"], :>, id2
    assert_equal "Nib", @items.where(id: nib_rows[0]["id"]).get(:name)
  end

  def test_update_returning_multiple_rows_and_empty_match
    id1 = @items.insert(name: "Pen", price: 100, status: "active")
    id2 = @items.insert(name: "Pad", price: nil, status: "gone")
    id3 = @items.insert(name: "Ink", price: 300, status: "active")

    updated = @items.where(status: "active").returning(:id, :price, :status)
                    .update(price: Spinoff.lit("coalesce(\"price\", ?) + ?", 0, 10), status: "sold")
    assert_equal [
      { "id" => id1, "price" => 110, "status" => "sold" },
      { "id" => id3, "price" => 310, "status" => "sold" }
    ], updated.sort_by { |r| r["id"] }

    # Zero matching rows returns [].
    assert_equal [], @items.where(name: "Missing").returning(:id).update(price: 1)

    # Unchanged dataset without returning still returns integer count.
    assert_equal 1, @items.where(id: id2).update(status: "archived")
  end

  def test_delete_returning_multiple_rows_and_empty_match
    id1 = @items.insert(name: "Pen", price: 100, status: "draft")
    id2 = @items.insert(name: "Pad", price: 200, status: "active")
    id3 = @items.insert(name: "Ink", price: 300, status: "draft")

    deleted = @items.where(status: "draft").returning(:id, :name).delete
    assert_equal [
      { "id" => id1, "name" => "Pen" },
      { "id" => id3, "name" => "Ink" }
    ], deleted.sort_by { |r| r["id"] }
    assert_equal [id2], @items.select_map(:id)

    assert_equal [], @items.where(status: "draft").returning.delete
    assert_equal 1, @items.where(id: id2).delete
  end

  def test_returning_chaining_order_and_joined_refusal
    id1 = @items.insert(name: "Pen", price: 100, status: "active")
    assert_equal [{ "id" => id1, "price" => 250 }],
                 @items.returning(:id, :price).where(name: "Pen").update(price: 250)
    assert_equal [{ "id" => id1 }],
                 @items.returning(:id).where(name: "Pen").delete

    @db.run("CREATE TABLE tags (id INTEGER PRIMARY KEY, item_id INTEGER)")
    joined = @items.join(:tags, item_id: :id).returning(:id)
    assert_raises(ArgumentError) { joined.update(price: 1) }
    assert_raises(ArgumentError) { joined.delete }
  end

  def test_returning_with_block_streams_rows_and_handles_break_and_nested_reads
    @items.insert(name: "Pen", price: 100, status: "active")
    @items.insert(name: "Ink", price: 200, status: "active")

    inserted = []
    ret = @items.returning(:id, :name).insert(name: "Nib", price: 50) { |row| inserted << row }
    assert_nil ret
    assert_equal [{ "id" => 3, "name" => "Nib" }], inserted

    updated = []
    ret = @items.where(status: "active").returning(:id, :price).update(price: 99) do |row|
      # Nested query while returning cursor is open must not reset the outer cursor.
      count = @items.count
      updated << [row["id"], row["price"], count]
    end
    assert_nil ret
    assert_equal [[1, 99, 3], [2, 99, 3]], updated.sort_by { |r| r[0] }

    # Early break releases the statement cleanly so subsequent queries work.
    seen = []
    @items.returning(:id).delete do |row|
      seen << row["id"]
      break
    end
    assert_equal 1, seen.length
    assert_equal 0, @items.count
    assert_equal 4, @items.insert(name: "Fresh", price: 10)
  end

  def test_bound_values_quotes_null_blob_unicode_empty_list_and_too_many_variables
    tricky = "O'Neil \"quoted\" Café ✓ ; DROP TABLE items; --"
    bytes = "\x00\x01\x7f\x80\xff\x00".b
    ts = Time.utc(2026, 12, 16, 5, 30, 0, 123_456)

    inserted = @items.returning(:id, :name, :price, :status, :raw)
                     .insert(name: tricky, price: nil, status: ts, raw: Spinoff.blob(bytes))
    assert_equal 1, inserted.length
    row = inserted.first
    assert_equal tricky, row["name"]
    assert_nil row["price"]
    assert_equal Spinoff.timestamp(ts), row["status"]
    assert_equal bytes, row["raw"]
    assert_equal Encoding::BINARY, row["raw"].encoding

    updated = @items.where(name: tricky).returning(:name, :price).update(price: nil, status: "it's ok")
    assert_equal [{ "name" => tricky, "price" => nil }], updated

    # Empty list produces 1 = 0, changes nothing, and returns [].
    assert_equal [], @items.where(id: []).returning(:id).update(price: 999)
    assert_equal [], @items.where(id: []).returning(:id).delete
    assert_equal 1, @items.count

    # Exceeding SQLite's maximum SQL variable count raises SQLiteError cleanly without breaking connection.
    max_vars = 32_766
    @db.fetch_all("PRAGMA compile_options").each do |opt|
      val = opt["compile_options"].to_s
      max_vars = val.delete_prefix("MAX_VARIABLE_NUMBER=").to_i if val.start_with?("MAX_VARIABLE_NUMBER=")
    end
    too_many = Array.new(max_vars + 1) { |idx| 1_000_000 + idx }
    err = assert_raises(Spinoff::SQLiteError) { @items.where(id: too_many).returning(:id).delete }
    assert_includes err.message, "too many SQL variables"
    assert_equal 1, @items.count
  end

  def test_returning_inside_rolled_back_transaction_and_observer
    events = []
    sink = Object.new
    sink.define_singleton_method(:hello) { |_a, _b| }
    sink.define_singleton_method(:query_start) { |_id, op, _cache, _src| events << [:start, op] }
    sink.define_singleton_method(:query_finish) { |rows, outcome| events << [:finish, rows, outcome] }
    sink.define_singleton_method(:phase_start) { |name| events << [:phase_start, name] }
    sink.define_singleton_method(:phase_finish) { |outcome| events << [:phase_finish, outcome] }
    sink.define_singleton_method(:transaction_start) { |_d, _s| }
    sink.define_singleton_method(:transaction_finish) { |_o| }

    @db.observer = sink
    @items.returning(:id).insert(name: "Pen", price: 100)
    @items.where(name: "Pen").returning(:id).update(price: 200) { |_row| }
    @items.where(name: "Missing").returning(:id).delete
    @db.observer = nil

    assert_equal [
      [:start, "insert"], [:finish, 1, "ok"],
      [:start, "update"], [:phase_start, "row"], [:phase_finish, "ok"], [:finish, 1, "ok"],
      [:start, "delete"], [:finish, 0, "ok"]
    ], events

    @db.transaction(rollback: true) do
      rows = @items.returning(:id, :name).insert(name: "Temp", price: 1)
      assert_equal [{ "id" => 2, "name" => "Temp" }], rows
    end
    assert_equal 1, @items.count
  end
end
