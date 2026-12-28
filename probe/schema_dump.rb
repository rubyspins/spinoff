# frozen_string_literal: true

# Parity probe for schema dump (Schema.dump / Schema.dump_sql) and down migrations.
require_relative "../lib/spinoff"

path = ARGV.fetch(0, "build/schema_dump.db")
copy_path = "#{path}.copy"
File.delete(path) if File.exist?(path)
File.delete(copy_path) if File.exist?(copy_path)

DB = Spinoff.sqlite(path, foreign_keys: true)

MIGS = [
  Spinoff::Migration.new(1, down: ->(s) { s.drop_table(:authors) }) do |s|
    s.create_table(:authors) do |t|
      t.primary_key :id
      t.string :name, null: false, default: "it's"
      t.boolean :active, null: false, default: true
      t.index :name, unique: true, name: "authors_unique_name"
    end
  end,
  Spinoff::Migration.new(2, down: lambda { |s|
    s.drop_table(:awards)
    s.drop_table(:books)
  }) do |s|
    s.create_table(:books) do |t|
      t.primary_key :id
      t.foreign_key :author_id, :authors, null: false, on_delete: :cascade
      t.string :title, null: false
      t.integer :pages, default: 0
      t.index %i[author_id title]
    end
    s.create_table(:awards) do |t|
      t.primary_key :id
      t.foreign_key :book_id, :books
      t.datetime :at, default: Spinoff.lit("CURRENT_TIMESTAMP")
    end
    s.run(%(CREATE UNIQUE INDEX "awards_once" ON "awards" ("book_id") WHERE "at" IS NOT NULL))
  end,
  Spinoff::Migration.new(3, down: ->(s) { s.drop_column(:books, :rating) }) do |s|
    s.add_column(:books, :rating, :float, default: 4.5)
  end
].freeze

def show(label, value) = puts("#{label}: #{value.inspect}")

show "up", Spinoff::Migrator.run(DB, MIGS)

sql = Spinoff::Schema.dump_sql(DB)
ruby_dump = Spinoff::Schema.dump(DB)
show "dump_sql_has_tables", [sql.include?("CREATE TABLE \"authors\""), sql.include?("CREATE TABLE \"books\""), !sql.include?("schema_info")]
show "dump_ruby", ruby_dump

fresh = Spinoff.sqlite(copy_path, foreign_keys: true)
fresh.run(sql)
show "roundtrip_equal", Spinoff::Schema.dump_sql(fresh) == sql
fresh.close
File.delete(copy_path) if File.exist?(copy_path)

# Down migrations: 3 -> 1 -> 0 -> 3
show "down_1", [Spinoff::Migrator.run(DB, MIGS, target: 1), DB.table_exists?(:books), DB.table_exists?(:authors)]
show "down_0", [Spinoff::Migrator.run(DB, MIGS, target: 0), DB.table_exists?(:authors)]
show "up_again", [Spinoff::Migrator.run(DB, MIGS), DB.table_exists?(:books)]

# Irreversible migration refuses cleanly
irrev = [Spinoff::Migration.new(1) { |s| s.create_table(:x) { |t| t.primary_key :id } }]
begin
  Spinoff::Migrator.run(DB, irrev, target: 0)
rescue Spinoff::MigrationError => e
  show "irrev_err", e.message.include?("database is at migration 3")
end

DB.run(<<~SQL)
  CREATE TABLE "people" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, -- the person's number
    "username" varchar COLLATE "NOCASE" NOT NULL, note text DEFAULT 'COLLATE RTRIM' CHECK (note <> 'x' COLLATE NOCASE));
  CREATE INDEX "exact_username" ON "people" ("username" COLLATE BINARY);
SQL
people = Spinoff::Schema.new(DB)
people.add_column(:people, :email, :string, collate: :nocase)
show "collations", Spinoff::Schema.dump(DB).lines.grep(/username|note|email/)
show "ignores case", [DB[:people].insert(username: "Bob", email: "B@x"), DB[:people].where(username: "bob", email: "b@X").count]
begin
  people.add_column(:people, :x, :string, collate: "loose")
rescue ArgumentError => e
  show "unknown collation", e.message
end

DB.close
