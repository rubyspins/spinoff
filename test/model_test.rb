require "minitest/autorun"
require_relative "../lib/spinoff/model"

module Library
  def self.db = @db
  def self.db=(db)
    @db = db
  end

  class Record < Spinoff::Model
    def self.db = Library.db
  end

  class Author < Record
    table :authors
    primary_key :code
    column :code, :string, null: false
    column :name, :string, null: false
    one_to_many :books, class_name: "Book", key: :author_code, reverse_order: :title
    one_to_one :portrait, class_name: "Portrait", key: :author_code
  end

  class Portrait < Record
    table :portraits
    column :id, :integer
    column :author_code, :string, null: false
    many_to_one :author, class_name: "Library::Author", key: :author_code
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
    many_to_one :lost, class_name: "Nowhere"

    attr_reader :trail

    def validate
      errors.add(:title, "is a swear word") if title == "darn"
      errors.add(:base, "A sold book needs an author") if sold && author_code.nil?
    end

    def before_validation = self.title = title&.strip
    def before_create = (@trail ||= []) << "create"
    def after_save
      (@trail ||= []) << "saved"
      raise ArgumentError, "refused" if pages == 13
    end
    def before_destroy = (@trail ||= []) << "destroy"
  end

  class Loan < Record
    table :loans
    primary_key :book_id, :reader
    column :book_id, :integer, null: false
    column :reader, :string, null: false
    column :note, :text
  end
end

class ModelTest < Minitest::Test
  include Library

  def setup
    Library.db = Spinoff.sqlite(":memory:")
    Library.db.run(<<~SQL)
      CREATE TABLE authors (code TEXT NOT NULL PRIMARY KEY, name TEXT NOT NULL);
      CREATE TABLE portraits (id INTEGER PRIMARY KEY, author_code TEXT NOT NULL);
      CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT NOT NULL UNIQUE, author_code TEXT, sold boolean NOT NULL DEFAULT 0,
                          tags TEXT, pages INTEGER, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
      CREATE TABLE loans (book_id INTEGER NOT NULL, reader TEXT NOT NULL, note TEXT, PRIMARY KEY (book_id, reader));
    SQL
    @soseki = Author.create(code: "soseki", name: "Soseki")
    @book = Book.create(title: " Botchan ", author_code: "soseki", tags: %w[school funny], pages: "240")
  end

  def test_create_casts_defaults_and_reads_back
    assert_equal 1, @book.id
    assert_equal ["Botchan", false, %w[school funny], 240], [@book.title, @book.sold, @book.tags, @book.pages]
    assert_kind_of Time, @book.created_at
    refute @book.new?
    assert_equal @book, Book[1]
    assert_equal "soseki", @soseki.pk
    assert_nil Book[99]
    assert_nil Book[nil]
    assert_raises(Spinoff::NoExistingObject) { Book.with_pk!(99) }
    assert_raises(ArgumentError) { Book.new(weight: 1) }
  end

  def test_update_writes_only_what_changed
    before = @book.updated_at
    @book.update(title: "Botchan")
    refute @book.changed?
    assert_equal before, @book.updated_at
    Library.db[:books].update(pages: 999)
    @book.update(sold: true)
    assert_equal [true, 240], [@book.sold, @book.pages]
    assert_equal 999, @book.refresh.pages
    assert_operator @book.updated_at, :>, before
    @book.title = "Kokoro"
    assert_equal [:title], @book.changed_columns
    @book.update(pages: Spinoff.lit("pages + 1"))
    assert_equal 1000, @book.pages
  end

  def test_previous_is_the_value_before_the_last_save
    @book.pages = 0
    assert_nil @book.previous(:pages) # before it was created
    @book.save
    @book.pages = 5
    @book.pages = 7
    @book.update(sold: true)
    assert_equal [0, 7, false, "Botchan"], [@book.previous(:pages), @book.pages, @book.previous("sold"), @book.previous(:title)]
    @book.save # changes nothing
    assert_equal [7, true], [@book.previous(:pages), @book.previous(:sold)]
    @book.update(pages: Spinoff.lit("pages + 1"))
    assert_equal [7, 8], [@book.previous(:pages), @book.pages]
    assert_equal 8, @book.refresh.previous(:pages)
    assert_equal 8, Book[@book.id].previous(:pages)
    assert_raises(ArgumentError) { @book.previous(:weight) }
  end

  def test_validation
    error = assert_raises(Spinoff::ValidationFailed) { Book.create(title: nil, pages: "many") }
    assert_equal "title is not present, pages is not a whole number", error.message
    assert_equal ["is not present"], error.errors.on(:title)
    assert_equal "title is longer than 20 characters",
                 assert_raises(Spinoff::ValidationFailed) { Book.create(title: "a" * 21) }.message
    assert_equal "A sold book needs an author",
                 assert_raises(Spinoff::ValidationFailed) { Book.create(title: "Sanshiro", sold: true) }.message
    assert_raises(Spinoff::ValidationFailed) { @book.update(sold: "maybe") }
    assert_raises(Spinoff::ValidationFailed) { @book.refresh.update(created_at: "yesterday") }
    refute Book.new(title: "darn").valid?
    assert_raises(Spinoff::UniqueConstraintViolation) { Book.create(title: "Botchan") }
    assert_equal 1, Book.count
  end

  def test_try_save_answers_the_record_or_false
    book = Book.new(title: "darn")
    assert_equal false, book.try_save
    assert_equal ["title is a swear word"], book.errors.full_messages
    assert book.new?
    assert_same book, book.set(title: "Kokoro").try_save
    assert_equal "Kokoro", Book[book.id].title

    assert_equal false, book.set(title: nil).try_save
    assert_equal "Kokoro", Book[book.id].title
  end

  def test_try_save_validates_once
    checks = 0
    book = Book.new(title: "Kokoro")
    book.define_singleton_method(:validate) { checks += 1 }
    book.try_save
    assert_equal 1, checks
  end

  def test_try_save_raises_everything_else
    assert_raises(Spinoff::UniqueConstraintViolation) { Book.new(title: "Botchan").try_save }
    assert_raises(ArgumentError) { Book.new(title: "Unlucky", pages: 13).try_save }

    book = Book.new(title: "Kokoro")
    book.define_singleton_method(:after_save) { Book.create(title: "darn") }
    assert_raises(Spinoff::ValidationFailed) { book.try_save }
    assert_empty book.errors
    assert_equal 1, Book.count
  end

  def test_try_save_undoes_what_before_validation_wrote
    book = Book.new(title: "darn")
    book.define_singleton_method(:before_validation) { Author.create(code: "ogai", name: "Ogai") }
    assert_equal false, book.try_save
    assert_nil Author["ogai"]
  end

  def test_hooks_run_in_the_transaction
    assert_equal %w[create saved], @book.trail
    assert_raises(ArgumentError) { Book.create(title: "Unlucky", pages: 13) }
    assert_equal 1, Book.count
    assert_equal %w[create saved destroy], @book.destroy.trail
    assert_equal 0, Book.count
    assert_raises(Spinoff::NoExistingObject) { @book.refresh }
    assert_raises(Spinoff::NoExistingObject) { @book.update(title: "Ghost") }
  end

  def test_associations
    Book.create(title: "Kokoro", author_code: "soseki")
    orphan = Book.create(title: "Anonymous")
    assert_equal "Soseki", @book.author.name
    assert_nil orphan.author
    assert_equal %w[Kokoro Botchan], @soseki.books.map { |b| b.title }
    assert_equal 1, @soseki.books_dataset.where(title: "Kokoro").count
    assert_nil @soseki.portrait
    Portrait.create(author_code: "soseki")
    assert_equal "soseki", @soseki.refresh.portrait.author.code
    @book.author_code = nil
    assert_nil @book.author
    assert_raises(ArgumentError) { Book.eager(:lost).all }
    assert_raises(ArgumentError) { Book.eager(:nothing).all }
  end

  def test_eager_loads_in_one_query
    Book.create(title: "Kokoro", author_code: "soseki")
    Book.create(title: "Anonymous")
    books = Book.order(:id).eager(:author).all
    Library.db[:authors].delete
    assert_equal ["Soseki", "Soseki", nil], books.map { |b| b.author&.name }
    Author.create(code: "x", name: "X")
    assert_equal [[]], Author.eager(:books).all.map { |a| a.books }
  end

  def test_datasets_of_records
    Book.create(title: "Kokoro", pages: 10)
    assert_equal %w[Botchan], Book.where("pages > ?", 100).map { |b| b.title }
    assert_equal "Kokoro", Book.reverse_order(:id).first.title
    assert_equal [1, 2], Book.order(:title).as_hash(:id).keys
    assert_equal [2], Book.where(id: Book.where(title: "Kokoro").select(:id)).select_map(:id)
    assert_equal 2, Book.where(sold: false).update(sold: true, pages: 1)
    assert_equal [true, true], Book.all.map { |b| b.sold }
    assert Book.where(pages: 1).any?
    assert Book.exclude(pages: 1).none?
    assert_equal 3, (Book.find_or_create(title: "New") { |b| b.pages = 3 }).pages
    assert_equal 2, Book.find_or_create(title: "Kokoro").id
  end

  def test_composite_keys
    Loan.create(book_id: 1, reader: "olena", note: "x" * 300)
    assert_equal [1, "olena"], Loan[1, "olena"].pk
    Loan[1, "olena"].update(note: "back")
    assert_equal "back", Loan[1, "olena"].note
    Loan[1, "olena"].delete
    assert_equal 0, Loan.count
  end

  def test_valid_with_null_false_timestamps_and_after_commit_hooks
    db = Spinoff.sqlite(":memory:")
    db.run("CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)")
    events = []
    note_class = Class.new(Spinoff::Model) do
      define_singleton_method(:db) { db }
      table :notes
      column :id, :integer
      column :title, :string, null: false
      column :created_at, :datetime, null: false
      column :updated_at, :datetime, null: false
      timestamps

      define_method(:after_create_commit) { events << [:create_commit, id, db.in_transaction?] }
      define_method(:after_update_commit) { events << [:update_commit, id, db.in_transaction?] }
      define_method(:after_destroy_commit) { events << [:destroy_commit, id, db.in_transaction?] }
      define_method(:after_commit) { events << [:commit, id, db.in_transaction?] }
    end

    # valid? before save must succeed when created_at/updated_at are nil and timestamps is enabled
    n = note_class.new(title: "Hello")
    assert n.valid?, "Expected valid? to pass with managed null: false timestamps, got: #{n.errors.full_messages.inspect}"

    n.save
    assert_equal [[:create_commit, 1, false], [:commit, 1, false]], events
    events.clear

    n.update(title: "Updated")
    assert_equal [[:update_commit, 1, false], [:commit, 1, false]], events
    events.clear

    # Rolled-back transaction must NOT fire after_*_commit hooks
    db.transaction(rollback: true) do
      n.update(title: "Rolled Back")
    end
    assert_equal [], events

    n.destroy
    assert_equal [[:destroy_commit, 1, false], [:commit, 1, false]], events
  end

  def test_schema_problems
    assert_equal [], Spinoff::Model.problems
    Library.db.run("ALTER TABLE loans ADD COLUMN due TEXT; ALTER TABLE books DROP COLUMN pages; DROP TABLE portraits;" \
                   "DROP TABLE authors; CREATE TABLE authors (code TEXT NOT NULL PRIMARY KEY, name TEXT)")
    assert_equal ["Library::Author: authors.name may be null", "Library::Portrait: no table portraits",
                  "Library::Book: books has no column pages", "Library::Loan: loans.due has no column in the class"],
                 Spinoff::Model.problems
  end
end
