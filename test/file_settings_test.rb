require "minitest/autorun"
require "tmpdir"
require_relative "../lib/spinoff"

# What an app sets for the file or connection itself, and tables that may be there already.
class FileSettingsTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    @db.create_table(:shelves) { |t| t.primary_key :id }
    @db.create_table(:books) do |t|
      t.primary_key :id
      t.foreign_key :shelf_id, :shelves
    end
  end

  def teardown = @db.close

  def test_user_version_stays_in_the_file
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite("#{dir}/app.db")
      assert_equal 0, db.user_version
      db.transaction { db.user_version = 7 }
      db.close
      again = Spinoff.sqlite("#{dir}/app.db")
      assert_equal 7, again.user_version
      again.close
    end
    assert_raises(ArgumentError) { @db.user_version = "1; DROP TABLE books" }
  end

  def test_without_foreign_keys
    assert_empty @db.foreign_key_violations
    answer = @db.without_foreign_keys { @db.transaction { @db[:books].insert(shelf_id: 9) } }
    assert_equal 1, answer
    assert_equal [{ "table" => "books", "rowid" => 1, "parent" => "shelves", "fkid" => 0 }], @db.foreign_key_violations
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { @db[:books].insert(shelf_id: 9) }
  end

  def test_foreign_keys_come_back_after_an_error_and_stay_off_if_they_were
    assert_raises(RuntimeError) { @db.without_foreign_keys { raise "no" } }
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { @db[:books].insert(shelf_id: 9) }
    loose = Spinoff.sqlite(":memory:", foreign_keys: false)
    loose.without_foreign_keys { nil }
    assert_equal 0, loose.single_value("PRAGMA foreign_keys", [])
    loose.close
  end

  def test_foreign_keys_cannot_be_turned_off_inside_a_transaction
    @db.transaction { assert_raises(ArgumentError) { @db.without_foreign_keys { nil } } }
  end

  def test_create_table_that_may_be_there
    2.times do
      @db.create_table?(:notes) do |t|
        t.primary_key :id
        t.text :body, null: false
        t.index :body
      end
      @db[:notes].insert(body: "kept")
    end
    assert_equal 2, @db[:notes].count
    assert_equal 1, @db[:sqlite_master].where(type: "index", tbl_name: "notes").count
    error = assert_raises(Spinoff::SQLiteError) { @db.create_table(:notes) { |t| t.primary_key :id } }
    assert_match(/already exists/, error.message)
  end
end
