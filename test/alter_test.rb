require "minitest/autorun"
require_relative "../lib/spinoff"

# Migrations that change existing tables.
class AlterTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("PRAGMA foreign_keys = ON")
    first = Spinoff::Migration.new(1) do |schema|
      schema.create_table(:people) do |t|
        t.integer :code, primary_key: true
        t.string :name, null: false
      end
      schema.create_table(:edits) do |t|
        t.primary_key :id
        t.foreign_key :author, :people, key: :code, null: false
        t.string :status, null: false, default: "open, or (so)"
        t.integer :word_id, null: false
        t.check :edits_status, status: ["open, or (so)", "closed"]
        t.index %i[word_id status]
      end
      schema.create_table(:events) { |t| t.foreign_key :edit_id, :edits, on_delete: :cascade }
    end
    @first = first
    Spinoff::Migrator.run(@db, [first])
    @db[:people].insert(code: 7, name: "Olena")
    @db[:edits].insert(author: 7, word_id: 1)
    @db[:edits].insert(author: 7, word_id: 2)
    @db[:edits].where(id: 2).delete
    @db[:events].insert(edit_id: 1)
  end

  def sql(name) = @db[:sqlite_master].where(name:).get(:sql)

  def test_foreign_key_names_a_column_and_check
    assert_includes sql("edits"), %("author" integer NOT NULL REFERENCES "people"("code"))
    assert_includes sql("edits"), %(CONSTRAINT "edits_status" CHECK ("status" IN ('open, or (so)', 'closed')))
    assert_raises(Spinoff::CheckConstraintViolation) { @db[:edits].insert(author: 7, word_id: 1, status: "lost") }
  end

  def test_allow_null_keeps_rows_references_indexes_and_numbering
    second = Spinoff::Migration.new(2) do |schema|
      schema.set_column_allow_null(:edits, :word_id)
      schema.add_foreign_key(:events, :person, :people, key: :code)
    end
    assert_equal 2, Spinoff::Migrator.run(@db, [@first, second])
    assert_equal 1, @db.single_value("PRAGMA foreign_keys", [])
    assert_equal [{ "edit_id" => 1, "person" => nil }], @db[:events].all
    assert_equal 3, @db[:edits].insert(author: 7, word_id: nil)
    refute_nil sql("edits_word_id_status_index")
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { @db[:events].insert(edit_id: 99) }
    assert_raises(Spinoff::ForeignKeyConstraintViolation) { @db[:events].insert(person: 8) }
    @db[:edits].where(id: 1).delete
    assert_equal 0, @db[:events].count
  end

  def test_not_null_is_refused_while_a_row_has_none
    loose = Spinoff::Migration.new(2) { |schema| schema.set_column_allow_null(:edits, :word_id) }
    strict = Spinoff::Migration.new(3) { |schema| schema.set_column_not_null(:edits, :word_id) }
    Spinoff::Migrator.run(@db, [@first, loose])
    id = @db[:edits].insert(author: 7)
    assert_raises(Spinoff::NotNullConstraintViolation) { Spinoff::Migrator.run(@db, [@first, loose, strict]) }
    assert_equal 2, Spinoff::Migrator.current(@db)
    @db[:edits].where(id:).delete
    Spinoff::Migrator.run(@db, [@first, loose, strict])
    assert_raises(Spinoff::NotNullConstraintViolation) { @db[:edits].insert(author: 7) }
  end

  def test_a_migration_that_breaks_a_reference_is_undone
    bad = Spinoff::Migration.new(2) { |schema| schema[:people].delete }
    error = assert_raises(Spinoff::ForeignKeyConstraintViolation) { Spinoff::Migrator.run(@db, [@first, bad]) }
    assert_includes error.message, "edits row 1 refers to no people"
    assert_equal [1, 1], [@db[:people].count, @db.single_value("PRAGMA foreign_keys", [])]
  end

  def test_null_changes_only_in_a_migration = assert_raises(ArgumentError) { Spinoff::Schema.new(@db).set_column_allow_null(:edits, :word_id) }
end
