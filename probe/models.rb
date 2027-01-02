# Spinoff::Model on CRuby and native: columns, validation, hooks, associations, datasets.
# Prints one line per check; bin/probe compares the two outputs.
require "date"
require_relative "../lib/spinoff/model"

def show(name, value) = puts("#{name}: #{value.inspect}")

path = ARGV[0] || "build/models.db"
DB = Spinoff.sqlite(path)
DB.run(<<~SQL)
  CREATE TABLE authors (code TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL);
  CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE, author_code TEXT, sold boolean NOT NULL DEFAULT 0,
                      tags TEXT, pages INTEGER, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
  CREATE TABLE loans (book_id INTEGER NOT NULL, reader TEXT NOT NULL, note TEXT, PRIMARY KEY (book_id, reader));
  CREATE TABLE members (id INTEGER PRIMARY KEY, org_id INTEGER NOT NULL, handle TEXT NOT NULL, email TEXT, role TEXT NOT NULL, age INTEGER);
SQL

module Library
  class Record < Spinoff::Model
    def self.db = DB
  end

  class Author < Record
    table :authors
    primary_key :code
    column :code, :string, null: false
    column :name, :string, null: false
    one_to_many :books, class_name: "Book", key: :author_code, order: :title
    one_to_one :first_book, class_name: "Library::Book", key: :author_code

    def greeting = "I am #{name}"
  end

  class Book < Record
    table :books
    timestamps
    column :id, :integer
    column :title, :string, null: false, limit: 20
    column :author_code, :string
    column :sold, :boolean, null: false, default: false
    column :tags, :json
    column :pages, :integer
    column :created_at, :datetime, null: false
    column :updated_at, :datetime, null: false
    many_to_one :author, class_name: "Author", key: :author_code

    def self.long = where("pages > ?", 100)

    def validate
      errors.add(:title, "is a swear word") if title == "darn"
      errors.add(:base, "A sold book needs an author") if sold && author_code.nil?
    end

    def before_validation = self.title = title&.strip

    def after_save
      raise ArgumentError, "refused" if pages == 13

      Book.create(title: "darn") if pages == 14
    end

    def before_destroy = puts("destroying #{title}")
  end

  class Loan < Record
    table :loans
    primary_key :book_id, :reader
    column :book_id, :integer, null: false
    column :reader, :string, null: false
    column :note, :text
  end

  class Member < Record
    table :members
    column :id, :integer
    column :org_id, :integer, null: false
    column :handle, :string, null: false
    column :email, :string
    column :role, :string, null: false
    column :age, :integer

    attr_accessor :password, :password_confirmation

    def validate
      validates_presence :handle, :role
      validates_length :handle, in: 3..12
      validates_format :handle, with: /\A[a-z0-9_]+\z/i
      validates_format :email, without: /\s/, allow_blank: true, message: "cannot contain spaces"
      validates_inclusion :role, in: %w[member mod admin]
      validates_numericality :age, only_integer: true, greater_than_or_equal_to: 13, allow_nil: true
      validates_uniqueness :handle, scope: :org_id, case_sensitive: false
      validates_confirmation :password, password_confirmation, value: password
    end
  end
end
include Library

def refused
  yield
  "accepted"
rescue Spinoff::ValidationFailed, Spinoff::UniqueConstraintViolation, Spinoff::NoExistingObject, ArgumentError => e
  "#{e.class}: #{e.message}"
end

soseki = Author.create(code: "soseki", name: "Soseki")
book = Book.create(title: " Botchan ", author_code: "soseki", tags: %w[school funny], pages: "240")
show "created", [book.id, book.title, book.sold, book.tags, book.pages, book.new?, book.created_at.is_a?(Time)]
show "found", [Book[1] == book, Book[99], Book[nil], Author["soseki"].greeting, soseki.pk]
show "to_h", Book[1].to_h.reject { |name, _| name == :created_at || name == :updated_at }
show "not present", refused { Book.create(title: nil, pages: "many") }
show "too long", refused { Book.create(title: "a" * 21) }
show "rules", [refused { Book.create(title: "Sanshiro", sold: true) }, refused { Book.create(title: "darn") }]
show "unique", refused { Book.create(title: "Botchan") }
darn = Book.new(title: "darn")
show "try_save refused", [darn.try_save, darn.errors.full_messages, darn.new?, Book.count]
mended = darn.set(title: "Mended").try_save
show "try_save saved", [mended ? mended.title : nil, darn.new?, Book.count]
darn.delete
show "try_save raises", [refused { Book.new(title: "Botchan").try_save }, refused { Book.new(title: "Unlucky", pages: 13).try_save }]
nested = Book.new(title: "Nested", pages: 14)
show "try_save raises for another record", [refused { nested.try_save }, nested.errors.empty?, Book.count]
show "hook undoes", [refused { Book.create(title: "Unlucky", pages: 13) }, Book.count]
show "unknown column", refused { Book.new({ weight: 1 }) }
book.title = "Botchan"
show "unchanged", book.changed?
book.sold = true
show "changed", [book.changed_columns, book.save.sold, book.changed?, Book[1].sold]
book.update(pages: Spinoff.lit("pages + 1"))
show "expression", [book.previous(:pages), book.pages, book.previous(:title), book.refresh.previous(:pages)]
show "author", [book.author.name, book.author.greeting]
Book.create(title: "Kokoro", author_code: "soseki", pages: 90)
Book.create(title: "Anonymous")
show "books", [soseki.books.map { |b| b.title }, soseki.books_dataset.where(sold: true).count, soseki.first_book.title]
show "eager", Book.order(:id).eager(:author).all.map { |b| [b.title, b.author&.name] }
show "eager many", Author.eager(:books).all.map { |a| a.books.length }
show "scope", Book.long.order(:title).map { |b| b.title }
show "dataset", [Book.reverse_order(:id).first.title, Book.first(title: "Kokoro").id, Book.order(:id).as_hash(:id).keys,
                 Book.where(id: Book.where(sold: true).select(:id)).select_map(:title)]
show "bulk", [Book.where(sold: false).update(sold: true, pages: 1), Book.all.map { |b| b.sold }, Book.exclude(pages: 1).count]
show "find_or_create", [Book.find_or_create(title: "Kokoro").id, Book.find_or_create(title: "Mon") { |b| b.pages = 3 }.pages]
Loan.create(book_id: 1, reader: "olena", note: "x" * 300)
Loan[1, "olena"].update(note: "back")
show "composite", [Loan[1, "olena"].pk, Loan[1, "olena"].note, Loan[1, "olena"].delete.note, Loan.count]
gone = Book[2].destroy
show "destroyed", [Book[2], refused { gone.refresh }, refused { gone.update({ title: "Ghost" }) }]
ada = Member.create(org_id: 1, handle: "Ada_1", email: "ada@example.com", role: "admin", age: 30)
ada.update(email: "ada2@example.com")
bad_member = Member.new(org_id: 1, handle: "a!", email: "a b", role: "guest", age: 10)
bad_member.password = "secret"
bad_member.password_confirmation = "wrong"
show "validation helpers", [bad_member.valid?, bad_member.errors.full_messages]
show "validation unique", [
  refused { Member.create(org_id: 1, handle: "ada_1", role: "member") },
  Member.create(org_id: 2, handle: "ada_1", role: "member").handle
]
# Not a Hash, but with an each of names and values, as a web framework's params.
class Params
  def initialize(*pairs) = @pairs = pairs
  def each = @pairs.each { |name, value| yield(name, value) }
end
by_params = Member.new(Params.new(["org_id", 3], %w[handle eve], %w[role member]))
by_params.set(Params.new(["age", 44])).save
by_params.update(Params.new(["email", "eve@example.com"], %w[age 45]))
show "values from params", [by_params.to_h, by_params.new?]
show "problems", Spinoff::Model.problems
DB.run("ALTER TABLE books DROP COLUMN pages")
show "a missing column", Spinoff::Model.problems
