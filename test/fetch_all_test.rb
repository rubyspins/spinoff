require "minitest/autorun"
require_relative "../lib/spinoff"

# Database#fetch_all is each_row collected: the same rows, values and binds, as an Array.
class FetchAllTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT)")
    @db.run("CREATE TABLE workshops (id INTEGER PRIMARY KEY, title TEXT, starts_at TEXT, capacity INTEGER, canceled_at TEXT, poster BLOB)")
    @db.run("CREATE TABLE bookings (id INTEGER PRIMARY KEY, workshop_id INTEGER, user_id INTEGER)")
    @db.run("CREATE TABLE confirmations (id INTEGER PRIMARY KEY, booking_id INTEGER, status TEXT, attempts INTEGER)")
    @db[:users].insert(name: "Mei", email: "mei@example.test")
    @db[:users].insert(name: "O'Neil \"Ken\"", email: "ken@example.test")
    [["将棋入門 Шахи", "2026-12-20 10:00:00.000000", 2, nil], ["Tsume", "2026-12-21 10:00:00.000000", 1, "2026-12-01"],
     ["Kifu", "2026-12-19 10:00:00.000000", 3, nil]].each do |title, at, cap, canceled|
      @db[:workshops].insert(title: title, starts_at: at, capacity: cap, canceled_at: canceled, poster: Spinoff.blob("\x00\xFF".b))
    end
    [[1, 1], [2, 1], [1, 2], [3, 2]].each { |w, u| @db[:bookings].insert(workshop_id: w, user_id: u) }
    @db[:bookings].select(:id).all.each { |b| @db[:confirmations].insert(booking_id: b["id"], status: b["id"].odd? ? "pending" : "sent", attempts: 0) }
  end

  def teardown = @db.close

  def collected(sql, binds)
    rows = []
    @db.each_row(sql, binds) { |row| rows << row }
    rows
  end

  def assert_same_as_each_row(sql, binds = [])
    rows = @db.fetch_all(sql, binds)
    assert_equal collected(sql, binds), rows
    rows
  end

  def test_aliases_nulls_utf8_blobs_and_quotes
    rows = assert_same_as_each_row("SELECT id AS workshop, title, canceled_at, poster FROM workshops ORDER BY id")
    assert_equal ["workshop", "title", "canceled_at", "poster"], rows.first.keys
    assert_equal "将棋入門 Шахи", rows.first["title"]
    assert_nil rows.first["canceled_at"]
    assert_equal "\x00\xFF".b, rows.first["poster"]
    assert_equal "O'Neil \"Ken\"", @db.fetch_all("SELECT name FROM users WHERE id = ?", [2]).first["name"]
  end

  def test_empty_result_and_default_binds
    assert_equal [], @db.fetch_all("SELECT * FROM users WHERE id = ?", [99])
    assert_equal 2, @db.fetch_all("SELECT * FROM users").length
  end

  def test_binds_are_values_never_sql
    hostile = "x' OR '1'='1"
    assert_equal [], @db.fetch_all("SELECT * FROM users WHERE name = ?", [hostile])
    assert_equal [{"v" => hostile}], @db.fetch_all("SELECT ? AS v", [hostile])
  end

  def test_each_call_returns_new_rows
    first = @db.fetch_all("SELECT id FROM users ORDER BY id")
    first.first["id"] = 42
    first << {"id" => 7}
    assert_equal [{"id" => 1}, {"id" => 2}], @db.fetch_all("SELECT id FROM users ORDER BY id")
  end

  def test_inside_a_query_with_the_same_sql
    sql = "SELECT id FROM users ORDER BY id"
    seen = []
    @db.each_row(sql, []) { |row| seen << [row["id"], @db.fetch_all(sql).length] }
    assert_equal [[1, 2], [2, 2]], seen
  end

  def test_errors_raise_and_the_database_stays_usable
    assert_raises(Spinoff::SQLiteError) { @db.fetch_all("SELECT * FROM nowhere") }
    assert_raises(Spinoff::SQLiteError) { @db.fetch_all("SELECT ?", [1, 2]) }
    assert_equal [{"n" => 2}], @db.fetch_all("SELECT count(*) AS n FROM users")
  end

  # Workshop Desk's three accumulators, as fetch_all calls.
  def test_desk_workshop_page_with_search_ordering_and_pagination
    sql = "SELECT w.*, w.capacity - (SELECT count(*) FROM bookings b WHERE b.workshop_id = w.id) AS remaining " \
          "FROM workshops w WHERE instr(lower(w.title), lower(?)) > 0 ORDER BY w.starts_at, w.id LIMIT ? OFFSET ?"
    page = assert_same_as_each_row(sql, ["", 2, 0])
    assert_equal [[3, 2], [1, 0]], page.map { |r| [r["id"], r["remaining"]] }
    assert_equal [2], assert_same_as_each_row(sql, ["", 2, 2]).map { |r| r["id"] }
    assert_equal [1], assert_same_as_each_row(sql, ["将棋", 2, 0]).map { |r| r["id"] }
  end

  def test_desk_bookings_for_a_user
    sql = "SELECT b.id, b.workshop_id, w.title, w.starts_at, w.canceled_at FROM bookings b " \
          "JOIN workshops w ON w.id = b.workshop_id WHERE b.user_id = ? ORDER BY w.starts_at, b.id"
    assert_equal [1, 2], assert_same_as_each_row(sql, [1]).map { |r| r["workshop_id"] }
  end

  def test_desk_pending_confirmations
    sql = "SELECT c.id, c.attempts, b.id AS booking_id, u.email, u.name, w.title, w.starts_at FROM confirmations c " \
          "JOIN bookings b ON b.id = c.booking_id JOIN users u ON u.id = b.user_id " \
          "JOIN workshops w ON w.id = b.workshop_id WHERE c.status = 'pending' ORDER BY c.id LIMIT ?"
    rows = assert_same_as_each_row(sql, [20])
    assert_equal [1, 3], rows.map { |r| r["booking_id"] }
    assert_equal [1], assert_same_as_each_row(sql, [1]).map { |r| r["id"] }
  end
end
