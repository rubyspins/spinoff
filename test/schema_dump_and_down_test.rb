# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/spinoff"

class SchemaDumpAndDownTest < Minitest::Test
  REVERSIBLE = [
    Spinoff::Migration.new(
      1,
      down: ->(s) { s.drop_table(:authors) }
    ) do |s|
      s.create_table(:authors) do |t|
        t.primary_key :id
        t.string :name, null: false, default: "it's"
        t.boolean :active, null: false, default: true
        t.index :name, unique: true, name: "authors_unique_name"
      end
    end,
    Spinoff::Migration.new(
      2,
      down: ->(s) { s.drop_table(:books) }
    ) do |s|
      s.create_table(:books) do |t|
        t.primary_key :id
        t.foreign_key :author_id, :authors, null: false, on_delete: :cascade
        t.string :title, null: false
        t.integer :pages, default: 0
        t.column :cover, :blob
        t.index [:author_id, :title]
      end
    end,
    Spinoff::Migration.new(
      3,
      down: ->(s) { s.drop_column(:books, :rating) }
    ) { |s| s.add_column(:books, :rating, :float, default: 4.5) }
  ].freeze

  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
  end

  def teardown
    @db.close
  end

  def test_schema_dump_and_dump_sql_round_trip
    Spinoff::Migrator.run(@db, REVERSIBLE)

    sql = Spinoff::Schema.dump_sql(@db)
    assert_includes sql, %(CREATE TABLE "authors")
    assert_includes sql, %(CREATE TABLE "books")
    assert_includes sql, %(CREATE UNIQUE INDEX "authors_unique_name")
    refute_includes sql, "schema_info"
    refute_includes sql, "sqlite_sequence"

    # Loading dump_sql into a fresh database recreates the exact schema.
    fresh = Spinoff.sqlite(":memory:", foreign_keys: true)
    fresh.run(sql)
    assert_equal sql, Spinoff::Schema.dump_sql(fresh)
    aid = fresh[:authors].insert(name: "Aya")
    fresh[:books].insert(author_id: aid, title: "Botchan", cover: Spinoff.blob("\x00\xff".b))
    assert_equal 1, fresh[:books].count
    fresh.close

    # Readable Ruby dump includes tables, types, defaults, FKs and indexes.
    ruby_dump = Spinoff::Schema.dump(@db)
    assert_includes ruby_dump, "schema.create_table(:authors) do |t|"
    assert_includes ruby_dump, "t.primary_key :id"
    assert_includes ruby_dump, %(t.string :name, null: false, default: "it's")
    assert_includes ruby_dump, "t.boolean :active, null: false, default: true"
    assert_includes ruby_dump, %(t.index :name, unique: true, name: "authors_unique_name")
    assert_includes ruby_dump, "t.foreign_key :author_id, :authors, null: false, on_delete: :cascade"
    assert_includes ruby_dump, "t.column :cover, :blob"
    assert_includes ruby_dump, "t.float :rating, default: 4.5"
    assert_includes ruby_dump, "t.index [:author_id, :title]"

    # Empty database dumps cleanly.
    empty_db = Spinoff.sqlite(":memory:")
    assert_equal "", Spinoff::Schema.dump_sql(empty_db)
    assert_includes Spinoff::Schema.dump(empty_db), "Spinoff.migration(1) do |schema|"
    empty_db.close
  end

  def test_schema_dump_rebuilds_special_indexes_defaults_and_reference_order
    @db.run(<<~SQL)
      CREATE TABLE "comments" ("id" integer PRIMARY KEY, "post_id" integer REFERENCES "posts",
        "at" timestamp DEFAULT CURRENT_TIMESTAMP, "n" integer DEFAULT ((1) + (2)), "body" text, "gone" integer);
      CREATE TABLE "posts" ("id" integer PRIMARY KEY, "parent_id" integer REFERENCES "posts");
      CREATE UNIQUE INDEX "live_body" ON "comments" ("body") WHERE "gone" IS NULL;
      CREATE INDEX "lower_body" ON "comments" (lower("body"));
      CREATE INDEX "body_desc" ON "comments" ("body" DESC);
    SQL
    dump = Spinoff::Schema.dump(@db)
    assert_operator dump.index("create_table(:posts)"), :<, dump.index("create_table(:comments)")

    before = Spinoff.migrations.length
    eval(dump) # rubocop:disable Security/Eval
    migration = Spinoff.migrations.pop
    assert_equal before, Spinoff.migrations.length
    fresh = Spinoff.sqlite(":memory:", foreign_keys: true)
    assert_equal 1, Spinoff::Migrator.run(fresh, [migration])
    2.times { fresh[:comments].insert(body: "same", gone: 1) }
    fresh[:comments].insert(body: "same")
    assert_raises(Spinoff::UniqueConstraintViolation) { fresh[:comments].insert(body: "same") }
    assert_equal 3, fresh[:comments].first["n"]
    assert_match(/\A\d{4}-/, fresh[:comments].first["at"])
    indexes = "SELECT name, sql FROM sqlite_master WHERE type = 'index' ORDER BY name"
    assert_equal @db.fetch_all(indexes), fresh.fetch_all(indexes)
    fresh.close
  end

  def test_schema_dump_keeps_collations
    @db.run(<<~SQL)
      CREATE TABLE "people" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL,
        "username" varchar COLLATE "NOCASE" NOT NULL, -- the person's name
        note text DEFAULT 'COLLATE RTRIM' CHECK (note <> 'x' COLLATE NOCASE),
        [plain] text COLLATE binary, "code" numeric collate rtrim);
      CREATE TABLE "logins" ("name" varchar COLLATE NOCASE REFERENCES "people" ("username"));
      CREATE UNIQUE INDEX "people_username_index" ON "people" ("username");
      CREATE INDEX "exact_username" ON "people" ("username" COLLATE BINARY);
      CREATE INDEX "loose_note" ON "people" ("note" COLLATE NOCASE);
    SQL
    dump = Spinoff::Schema.dump(@db)
    assert_includes dump, %(t.string :username, null: false, collate: "NOCASE"\n)
    assert_includes dump, %(t.text :note, default: "COLLATE RTRIM"\n)
    assert_includes dump, "t.text :plain\n"
    assert_includes dump, %(t.column :code, :float, collate: "RTRIM"\n)
    assert_includes dump, %(t.foreign_key :name, :people, type: :string, key: :username, collate: "NOCASE"\n)
    assert_includes dump, "t.index :username, unique: true\n"

    eval(dump) # rubocop:disable Security/Eval
    fresh = Spinoff.sqlite(":memory:")
    Spinoff::Migrator.run(fresh, [Spinoff.migrations.pop])
    assert_equal dump, Spinoff::Schema.dump(fresh)
    fresh.close
  end

  def test_down_migrations_step_back_and_refuse_irreversible
    assert_equal 3, Spinoff::Migrator.run(@db, REVERSIBLE)
    assert @db.table_exists?(:books)

    # Step down from 3 to 1 (reverts 3 then 2).
    assert_equal 1, Spinoff::Migrator.run(@db, REVERSIBLE, target: 1)
    assert_equal 1, Spinoff::Migrator.current(@db)
    refute @db.table_exists?(:books)
    assert @db.table_exists?(:authors)

    # Step down all the way to 0.
    assert_equal 0, Spinoff::Migrator.run(@db, REVERSIBLE, target: 0)
    assert_equal 0, Spinoff::Migrator.current(@db)
    refute @db.table_exists?(:authors)

    # Migrate back up cleanly.
    assert_equal 3, Spinoff::Migrator.run(@db, REVERSIBLE)
    assert @db.table_exists?(:books)

    # Refuses negative target.
    assert_raises(ArgumentError) { Spinoff::Migrator.run(@db, REVERSIBLE, target: -1) }

    # Refuses down migration if any step lacks a down block (without applying partial reverts).
    mixed = [
      Spinoff::Migration.new(1) { |s| s.create_table(:t1) { |t| t.primary_key :id } },
      Spinoff::Migration.new(2, down: ->(s) { s.drop_table(:t2) }) { |s| s.create_table(:t2) { |t| t.primary_key :id } }
    ]
    db2 = Spinoff.sqlite(":memory:")
    Spinoff::Migrator.run(db2, mixed)
    assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(db2, mixed, target: 0) }
    assert_equal 2, Spinoff::Migrator.current(db2)
    assert db2.table_exists?(:t2)
    db2.close
  end

  def test_down_migration_with_backup
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite(File.join(dir, "app.db"))
      Spinoff::Migrator.run(db, REVERSIBLE)
      backup = File.join(dir, "app.db.pre-down")
      assert_equal 1, Spinoff::Migrator.run(db, REVERSIBLE, target: 1, backup: backup)
      copy = Spinoff.sqlite(backup)
      assert_equal 3, Spinoff::Migrator.current(copy)
      assert copy.table_exists?(:books)
      copy.close
      db.close
    end
  end
end
