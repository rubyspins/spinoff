require "minitest/autorun"
require_relative "../lib/spinoff"

class SchemaTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @schema = Spinoff::Schema.new(@db)
    @schema.create_table(:users) do |t|
      t.primary_key :id
      t.integer :telegram_id, unique: true
      t.string :name, null: false, default: ""
    end
  end

  def one_line(sql) = sql.strip.gsub("\n", " ")

  def sqlite_sql(name) = @db[:sqlite_master].where(name: name).get(:sql)

  def test_create_table_writes_sequel_shaped_sql
    assert_equal one_line(<<~SQL), sqlite_sql("users")
      CREATE TABLE "users" ("id" integer NOT NULL PRIMARY KEY AUTOINCREMENT,
      "telegram_id" integer UNIQUE, "name" varchar(255) DEFAULT ('') NOT NULL)
    SQL
  end

  def test_foreign_keys_constraints_and_indexes
    @schema.create_table(:srs_items) do |t|
      t.foreign_key :user_id, :users, null: false, on_delete: :cascade
      t.string :term_id, null: false
      t.integer :stage, null: false, default: 0
      t.unique [:user_id, :term_id]
      t.index [:user_id, :stage]
      t.index :term_id, unique: true
    end
    assert_equal one_line(<<~SQL), sqlite_sql("srs_items")
      CREATE TABLE "srs_items" ("user_id" integer NOT NULL REFERENCES "users" ON DELETE CASCADE,
      "term_id" varchar(255) NOT NULL, "stage" integer DEFAULT (0) NOT NULL, UNIQUE ("user_id", "term_id"))
    SQL
    assert_equal %(CREATE INDEX "srs_items_user_id_stage_index" ON "srs_items" ("user_id", "stage")),
                 sqlite_sql("srs_items_user_id_stage_index")
    assert_match(/\ACREATE UNIQUE INDEX "srs_items_term_id_index"/, sqlite_sql("srs_items_term_id_index"))
  end

  def test_composite_and_column_primary_keys
    @schema.create_table(:days) do |t|
      t.foreign_key :user_id, :users, null: false, on_delete: :cascade
      t.string :day, null: false
      t.primary_key [:user_id, :day]
    end
    @schema.create_table(:goals) do |t|
      t.foreign_key :user_id, :users, null: false, on_delete: :cascade, primary_key: true
      t.string :code, primary_key: false
    end
    assert_match(/PRIMARY KEY \("user_id", "day"\)\)\z/, sqlite_sql("days"))
    assert_match(/"user_id" integer NOT NULL PRIMARY KEY REFERENCES "users" ON DELETE CASCADE/, sqlite_sql("goals"))
  end

  def test_alter_operations
    @schema.add_column(:users, :avatar, :string)
    @schema.add_column(:users, :score, :integer, null: false, default: 0)
    @schema.rename_column(:users, :avatar, :picture)
    @schema.add_index(:users, [:name, :score])
    @db[:users].insert(name: "a")
    assert_equal({"picture" => nil, "score" => 0}, @db[:users].select(:picture, :score).first)
    refute_nil sqlite_sql("users_name_score_index")
    @schema.drop_index(:users, [:name, :score])
    assert_nil sqlite_sql("users_name_score_index")
    @schema.drop_column(:users, :picture)
    @schema.rename_table(:users, :people)
    assert_equal 1, @db[:people].count
    @schema.drop_table(:people)
    assert_nil sqlite_sql("people")
  end

  def test_changing_null_reads_sql_written_by_hand
    @db.run(<<~SQL)
      CREATE TABLE notes (id integer PRIMARY KEY, -- the note's number, never reused
        /* what (it) says, */ "the body" text,
        [a, b] text NOT NULL, code text DEFAULT 'x -- y, /* z')
    SQL
    @db[:notes].insert("the body" => "hi", "a, b" => "c")
    @schema.set_column_not_null(:notes, "the body")
    @schema.set_column_allow_null(:notes, "a, b")
    assert_equal({"id" => 1, "the body" => "hi", "a, b" => "c", "code" => "x -- y, /* z"}, @db[:notes].first)
    assert_raises(Spinoff::NotNullConstraintViolation) { @db[:notes].insert("a, b" => "c") }
    @db[:notes].insert("the body" => "no code")
    assert_equal 2, @db[:notes].count
  end

  def test_collations
    @schema.create_table(:members) do |t|
      t.string :username, null: false, default: "", unique: true, collate: "NOCASE"
      t.text :note, collate: :rtrim
      t.foreign_key :invited_by, :members, type: :string, key: :username, collate: "NOCASE"
    end
    @schema.add_column(:members, :email, :string, collate: :nocase)
    assert_equal one_line(<<~SQL), sqlite_sql("members")
      CREATE TABLE "members" ("username" varchar(255) COLLATE NOCASE DEFAULT ('') NOT NULL UNIQUE,
      "note" text COLLATE RTRIM,
      "invited_by" varchar(255) COLLATE NOCASE REFERENCES "members"("username"), "email" varchar(255) COLLATE NOCASE)
    SQL
    @db[:members].insert(username: "Bob", email: "Bob@example.com")
    assert_equal "Bob", @db[:members].where(username: "bob", email: "BOB@example.com").get(:username)
    assert_raises(Spinoff::UniqueConstraintViolation) { @db[:members].insert(username: "bob") }

    @schema.set_column_not_null(:members, :email)
    @schema.set_column_allow_null(:members, :username)
    assert_equal 1, @db[:members].where(username: "bob", email: "BOB@example.com").count

    error = assert_raises(ArgumentError) { @schema.add_column(:members, :x, :string, collate: "NOCASE; --") }
    assert_equal 'SQLite has no collation "NOCASE; --": use NOCASE, RTRIM or BINARY', error.message
  end

  def test_unknown_type
    assert_raises(ArgumentError) { @schema.add_column(:users, :x, :money) }
  end

  # The DDL Sequel writes for DateTime and TrueClass columns.
  def test_datetime_and_boolean_columns
    @schema.create_table(:goods) do |t|
      t.datetime :made_at, null: false
      t.boolean :visible, null: false, default: true
    end
    @schema.add_column(:goods, :sold_at, :datetime)
    assert_equal one_line(<<~SQL), sqlite_sql("goods")
      CREATE TABLE "goods" ("made_at" timestamp NOT NULL, "visible" boolean DEFAULT (1) NOT NULL, "sold_at" timestamp)
    SQL
  end

  def test_a_database_creates_and_drops_tables_itself
    @db.create_table(:pens) do |t|
      t.primary_key :id
      t.string :name, null: false
      t.index :name
    end
    @db.add_index(:pens, [:name, :id], unique: true, name: "pens_unique")
    assert_equal 1, @db[:pens].insert(name: "Fude")
    indexes = @db.fetch_all("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'pens' ORDER BY name", [])
    assert_equal ["pens_name_index", "pens_unique"], indexes.map { |row| row["name"] }

    @db.drop_table(:pens)
    assert_raises(Spinoff::SQLiteError) { @db[:pens].count }
  end
end
