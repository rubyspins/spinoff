require "minitest/autorun"
require_relative "../lib/spinoff"

# A Query is built once, with no connection, and run on any connection with values.
class QueryTest < Minitest::Test
  ITEMS = Spinoff.from(:items)
  BY_KIND = ITEMS.where(kind: Spinoff::ARG).order(:id).query
  CHEAP = ITEMS.where(kind: Spinoff::ARG).where("price < ?", 100).where("name != ?", Spinoff::ARG).select(:name).query
  ORDERED = ITEMS.where(kind: Spinoff::ARG).order(Spinoff.lit("abs(price - ?), id", Spinoff::ARG)).select(:name).query

  def setup = @db = database(["Pen", "write", 50], ["Ink", "write", 300], ["Pad", "paper", 80])

  def database(*rows)
    db = Spinoff.sqlite(":memory:")
    db.create_table(:items) do |t|
      t.primary_key :id
      t.text :name
      t.text :kind
      t.integer :price
    end
    db[:items].import(%i[name kind price], rows)
    db
  end

  def test_each_way_to_read
    assert_equal %(SELECT * FROM "items" WHERE ("kind" = ?) ORDER BY "id"), BY_KIND.sql
    assert_equal %w[Pen Ink], BY_KIND.all(@db, "write").map { |row| row["name"] }
    assert_equal "Pen", BY_KIND.first(@db, "write")["name"]
    assert_nil BY_KIND.first(@db, "none")
    assert_equal [1, 2], BY_KIND.select_map(@db, "write")
    assert_equal [3, "Pad", "paper", 80], BY_KIND.select_rows(@db, "paper").first
    assert_equal 1, BY_KIND.get(@db, "write")
    assert_equal 2, BY_KIND.count(@db, "write")
    assert BY_KIND.any?(@db, "paper")
    assert BY_KIND.empty?(@db, "none")
    names = []
    BY_KIND.each(@db, "write") { |row| names << row["name"] }
    assert_equal %w[Pen Ink], names
  end

  def test_runs_on_any_connection
    other = database(["Nib", "write", 10])
    assert_equal ["Nib"], CHEAP.select_map(other, "write", "x")
    assert_equal ["Pen"], CHEAP.select_map(@db, "write", "x")
  end

  def test_values_fill_the_placeholders_between_constants
    assert_equal [], CHEAP.select_map(@db, "write", "Pen")
    assert CHEAP.any?(@db, "paper", "x")
    assert_equal %w[Ink Pen], ORDERED.select_map(@db, "write", 290)
    assert ORDERED.any?(@db, "write", 290), "the order's value is not in the existence check"
    assert_equal 2, ORDERED.count(@db, "write", 290)
  end

  def test_refuses_the_wrong_number_of_values
    error = assert_raises(ArgumentError) { CHEAP.all(@db, "write") }
    assert_equal "the query takes 2 values, got 1", error.message
    assert_raises(ArgumentError) { BY_KIND.any?(@db, "write", 1) }
  end

  def test_a_dataset_with_a_connection_makes_one_too
    query = @db[:items].where(id: Spinoff::ARG).query
    assert_equal "Ink", query.first(@db, 2)["name"]
  end

  def test_a_list_is_one_value_of_any_length
    named = ITEMS.where(name: Spinoff::LIST, kind: Spinoff::ARG).order(:id).query
    assert_equal %(SELECT * FROM "items" WHERE ("name" IN (SELECT value FROM json_each(?)) AND "kind" = ?) ORDER BY "id"), named.sql
    assert_equal [1, 2], named.select_map(@db, %w[Pen Ink Pad], "write")
    assert_equal 1, named.count(@db, ["Pen"], "write")
    assert named.empty?(@db, [], "write")
    assert named.any?(@db, ["Ink"], "write")

    ids = ITEMS.where(id: Spinoff::LIST).query
    assert_equal [1, 3], ids.select_map(@db, [1, 3, nil])
    assert_equal [1, 2, 3], ids.select_map(@db, (1..5000).to_a), "past the bind limit"
    assert_equal [2], ITEMS.exclude(id: Spinoff::LIST).query.select_map(@db, [1, 3])
  end

  def test_a_list_keeps_its_values_as_they_are
    db = Spinoff.sqlite(":memory:")
    db.create_table(:notes) do |t|
      t.text :body
      t.float :score
    end
    texts = ["a\"b", "c\\d", "e\nf\u0001", "山田", "[1]", "O'Neil"]
    texts.each { |text| db[:notes].insert(body: text, score: 1.5) }
    query = Spinoff.from(:notes).where(body: Spinoff::LIST).query
    texts.each { |text| assert_equal [text], query.select_map(db, [text]) }
    assert_equal texts.size, Spinoff.from(:notes).where(score: Spinoff::LIST).query.count(db, [1.5])

    at = Time.utc(2026, 12, 22, 10)
    db[:notes].insert(body: at)
    assert_equal 1, query.count(db, [at])
  end

  def test_a_list_refuses_what_it_cannot_hold
    query = ITEMS.where(id: Spinoff::LIST).query
    ["1", 1, nil, [Spinoff.blob("x")], [[1]], [Float::NAN]].each do |bad|
      assert_raises(ArgumentError, bad.inspect) { query.all(@db, bad) }
    end
    assert_raises(ArgumentError) { @db[:items].where(id: Spinoff::LIST).all }
  end

  def test_an_argument_needs_a_query
    assert_raises(ArgumentError) { @db[:items].where(id: Spinoff::ARG).all }
    assert_raises(ArgumentError) { ITEMS.limit(Spinoff::ARG).query }
    error = assert_raises(ArgumentError) { ITEMS.where(id: 1).all }
    assert_match(/no connection/, error.message)
  end

  def test_arg_works_inside_open_and_closed_ranges
    at_least = ITEMS.where(price: Spinoff::ARG..).select(:name).order(:id).query
    assert_equal %(SELECT "name" FROM "items" WHERE ("price" >= ?) ORDER BY "id"), at_least.sql
    assert_equal %w[Ink Pad], at_least.select_map(@db, 80)

    up_to = ITEMS.where(price: ..Spinoff::ARG).select(:name).order(:id).query
    assert_equal %w[Pen Pad], up_to.select_map(@db, 80)

    between = ITEMS.where(price: Spinoff::ARG..Spinoff::ARG).select(:name).order(:id).query
    assert_equal %w[Pen Pad], between.select_map(@db, 50, 100)
    refute_equal Spinoff::ARG, 50
  end
end
