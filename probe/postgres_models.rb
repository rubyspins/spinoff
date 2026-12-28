# frozen_string_literal: true

# PostgreSQL Spinoff::Model parity probe (CRuby vs Spinel native FFI).
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/model"

url = ARGV[0] || ENV.fetch("SPINOFF_PG_URL")
schema_name = "probe_pg_models"

DB = Spinoff.postgres(url)
DB.run("DROP SCHEMA IF EXISTS #{Spinoff.quote(schema_name)} CASCADE")
DB.run("CREATE SCHEMA #{Spinoff.quote(schema_name)}")
DB.run("SET search_path TO #{Spinoff.quote(schema_name)}")

Spinoff::Migrator.run(DB, [
                        Spinoff::Migration.new(1) do |s|
                          s.create_table(:authors) do |t|
                            t.string :code, primary_key: true
                            t.string :name, null: false
                          end
                          s.create_table(:books) do |t|
                            t.primary_key :id
                            t.string :title, null: false, unique: true
                            t.string :author_code
                            t.boolean :sold, null: false, default: false
                            t.integer :pages
                            t.date :published_on
                            t.text :tags
                            t.datetime :created_at
                            t.datetime :updated_at
                          end
                        end
                      ])

class AppModel < Spinoff::Model
  def self.db = DB
end

class Author < AppModel
  table :authors
  primary_key :code
  column :code, :string, null: false
  column :name, :string, null: false
  one_to_many :books, class_name: "Book", key: :author_code, order: :id
end

class Book < AppModel
  table :books
  timestamps
  column :id, :integer
  column :title, :string, null: false
  column :author_code, :string
  column :sold, :boolean, null: false, default: false
  column :pages, :integer
  column :published_on, :date
  column :tags, :json
  column :created_at, :datetime
  column :updated_at, :datetime
  many_to_one :author, class_name: "Author", key: :author_code

  def validate
    validates_presence :title
    validates_length :title, minimum: 2, maximum: 50
    validates_numericality :pages, only_integer: true, greater_than: 0, allow_nil: true
    validates_uniqueness :title, case_sensitive: false
  end
end

def show(label, value) = puts "#{label}: #{value.inspect}"

show "problems", Spinoff::Model.problems
soseki = Author.create(code: "soseki", name: "Natsume Soseki")
book = Book.create(title: "Botchan", author_code: "soseki", pages: 240, published_on: Date.new(1906, 4, 1), tags: %w[school funny])
show "created", [book.id, book.title, book.sold, book.pages, book.published_on.iso8601, book.tags, book.created_at.is_a?(Time)]

book.sold = false
show "unchanged_bool", book.changed?

book.update(sold: true)
show "updated", [Book[book.id].sold, Book.where(id: book.id).eager(:author).all.first.author.name]
dup_book = Book.new(title: "BOTCHAN", pages: 0)
show "validations", [dup_book.valid?, dup_book.errors.full_messages]
show "assoc", soseki.books.map { |b| b.title }
show "bulk", [Book.where(sold: true).update(sold: false), Book.all.map { |b| b.sold }]

DB.run("DROP SCHEMA #{Spinoff.quote(schema_name)} CASCADE")
DB.close
