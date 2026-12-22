require "minitest/autorun"
require "json"
require_relative "../lib/spinoff"

# The text of JSON and PostgreSQL array values, and what SQLite makes of the shared helpers.
class ValuesTest < Minitest::Test
  def test_json
    value = {name: "a\"b\\c\n\u0001山", "list" => [1, 2.5, nil, true, false], deep: {k: []}}
    assert_equal JSON.parse(JSON.generate(value)), JSON.parse(Spinoff.json(value).text)
    assert_equal '{"at":"2026-12-22 10:00:00.000000"}', Spinoff.json({at: Time.utc(2026, 12, 22, 10)}).text
    assert_equal '[{"a":1}]', Spinoff.json([Spinoff.json({a: 1})]).text
    assert_raises(ArgumentError) { Spinoff.json(Float::INFINITY) }
    assert_raises(ArgumentError) { Spinoff.json([Spinoff.blob("x")]) }
  end

  def test_array_text
    assert_equal "{1,2.5,NULL,t,f}", Spinoff.array_text([1, 2.5, nil, true, false])
    assert_equal '{plain,"a b","a\"b","c\\\\d","","null","{x}"}', Spinoff.array_text(["plain", "a b", "a\"b", "c\\d", "", "null", "{x}"])
    assert_equal "{{1,2},{3,4}}", Spinoff.array_text([[1, 2], [3, 4]])
    assert_equal "{}", Spinoff.array_text([])
  end

  def test_array
    assert_nil Spinoff.array(nil)
    [[], ["a"], ["a b", nil, "NULL", "", "q\"\\,{}", "山"], [["a", "b"], ["c", nil]]].each do |list|
      assert_equal list, Spinoff.array(Spinoff.array_text(list))
    end
    assert_equal [1, nil, -3], Spinoff.array("{1,NULL,-3}", :integer)
    assert_equal [1.5], Spinoff.array("{1.5}", :float)
    assert_equal [true, false], Spinoff.array("{t,f}", :boolean)
    assert_equal [7, 8], Spinoff.array("[0:1]={7,8}", :integer)
    assert_equal [Time.utc(2026, 1, 2, 3, 4, 5)], Spinoff.array('{"2026-01-02 03:04:05"}', :datetime)
    ["", "a", "{", "{a", "{a}b", "{\"a", "{a,}", "[x"].each { |bad| assert_raises(ArgumentError, bad) { Spinoff.array(bad) } }
    assert_raises(ArgumentError) { Spinoff.array("{}", :other) }
  end

  def test_on_sqlite
    db = Spinoff.sqlite(":memory:")
    db.create_table(:items) do |t|
      t.uuid :id
      t.jsonb :data
      t.timestamptz :at
    end
    items = db[:items]
    items.insert(id: "x", data: {address: {city: "Kyiv"}, tags: ["a", "b"], "it's" => 1})
    city = Spinoff.json_at(:data, :address, :city)
    assert_equal 1, items.where(city => "Kyiv").count
    assert_equal ["Kyiv", "b", 1], items.select_rows(city, Spinoff.json_at(:data, :tags, 1), Spinoff.json_at(:data, "it's")).first
    assert_equal 1, items.where(Spinoff.ilike(city, "KY%")).count
    assert_equal 1, items.where(Spinoff.ilike(:id, "X")).count
    assert_raises(ArgumentError) { Spinoff.json_at(:data) }

    assert_equal "x", db.transaction { items.for_update.skip_locked.first["id"] }
    refute_match(/FOR/, items.for_update.sql)
    assert_raises(ArgumentError) { items.skip_locked }
    assert_raises(ArgumentError) { items.for_update.skip_locked.nowait }
    assert_nil db.transaction(immediate: true) { db.advisory_lock("jobs") }
    assert_raises(ArgumentError) { db.advisory_lock("jobs") }
    assert_raises(ArgumentError) { db.listen(:jobs) }
    assert_raises(ArgumentError) { db.notify(:jobs) }
    assert_raises(ArgumentError) { db.create_table(:bad) { |t| t.array :tags, :text } }
  end
end
