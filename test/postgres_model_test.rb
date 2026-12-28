# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/model"

class PostgresModelTest < Minitest::Test
  class PgRecord < Spinoff::Model
    def self.db=(database)
      @current_db = database
    end

    def self.db = PgRecord.instance_variable_get(:@current_db)
  end

  class PgAuthor < PgRecord
    table :pg_m_authors
    primary_key :code
    column :code, :string, null: false
    column :name, :string, null: false
    one_to_many :books, class_name: "PgBook", key: :author_code, order: :id, dependent: :destroy
    one_to_one :first_book, class_name: "PgBook", key: :author_code
  end

  class PgBook < PgRecord
    table :pg_m_books
    timestamps
    column :id, :integer
    column :title, :string, null: false
    column :author_code, :string
    column :sold, :boolean, null: false, default: false
    column :pages, :integer
    column :rating, :float
    column :published_on, :date
    column :tags, :json
    column :created_at, :datetime
    column :updated_at, :datetime
    many_to_one :author, class_name: "PgAuthor", key: :author_code

    def validate
      errors.add(:base, "A sold book needs an author") if sold && author_code.nil?
    end
  end

  class PgValidatedAuthor < PgRecord
    table :pg_m_authors
    primary_key :code
    column :code, :string, null: false
    column :name, :string, null: false

    def validate
      validates_presence :code, :name
      validates_uniqueness :name, case_sensitive: false
    end
  end

  class PgShelfItem < PgRecord
    table :pg_m_shelf_items
    primary_key :shelf_id, :book_id
    column :shelf_id, :integer, null: false
    column :book_id, :integer, null: false
  end

  class PgDrift < PgRecord
    table :pg_m_authors
    primary_key :code
    column :code, :string, null: false
    column :name, :string, null: true # DB has NOT NULL
    column :ghost, :string
  end

  PG_MODEL_CLASSES = [PgRecord, PgAuthor, PgBook, PgShelfItem, PgDrift, PgValidatedAuthor].freeze
  PG_MODEL_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    PG_MODEL_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db = Spinoff.postgres(@url)
    @schema_name = "spinoff_pg_model_#{Process.pid}_#{rand(1_000_000)}"
    @db.run("CREATE SCHEMA #{Spinoff.quote(@schema_name)}")
    @db.run("SET search_path TO #{Spinoff.quote(@schema_name)}")
    PgRecord.db = @db

    Spinoff::Migrator.run(@db, [
                            Spinoff::Migration.new(1) do |s|
                              s.create_table(:pg_m_authors) do |t|
                                t.string :code, primary_key: true
                                t.string :name, null: false
                              end
                              s.create_table(:pg_m_books) do |t|
                                t.primary_key :id
                                t.string :title, null: false, unique: true
                                t.string :author_code
                                t.boolean :sold, null: false, default: false
                                t.integer :pages
                                t.float :rating
                                t.date :published_on
                                t.text :tags
                                t.datetime :created_at
                                t.datetime :updated_at
                              end
                              s.create_table(:pg_m_shelf_items) do |t|
                                t.integer :shelf_id, null: false
                                t.integer :book_id, null: false
                                t.primary_key %i[shelf_id book_id]
                              end
                            end
                          ])
  end

  def teardown
    PG_MODEL_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    PgRecord.db = nil
    return unless @db && !@db.connection.bad?

    @db.run("DROP SCHEMA IF EXISTS #{Spinoff.quote(@schema_name)} CASCADE")
    @db.close
  end

  def test_crud_types_validations_and_associations
    soseki = PgAuthor.create(code: "soseki", name: "Natsume Soseki")
    assert_equal "soseki", soseki.pk

    day = Date.new(1906, 4, 1)
    book = PgBook.create(
      title: "Botchan",
      author_code: "soseki",
      pages: 240,
      rating: 4.5,
      published_on: day,
      tags: %w[school classic]
    )
    assert_equal 1, book.id
    assert_equal false, book.sold
    assert_equal 240, book.pages
    assert_in_delta 4.5, book.rating, 1e-9
    assert_equal day, book.published_on
    assert_equal %w[school classic], book.tags
    assert_kind_of Time, book.created_at
    assert_kind_of Time, book.updated_at

    # Writing same boolean value does not mark changed
    book.sold = false
    refute book.changed?

    book.update(sold: true)
    assert_equal true, PgBook[book.id].sold

    # Validation and unique constraint pass through
    assert_raises(Spinoff::ValidationFailed) { PgBook.create(title: "NoAuthor", sold: true) }
    assert_raises(Spinoff::ValidationFailed) { book.update(sold: "maybe") }
    assert_raises(Spinoff::UniqueConstraintViolation) { PgBook.create(title: "Botchan") }

    # Associations and eager loading
    loaded = PgBook.where(id: book.id).eager(:author).all
    assert_equal "Natsume Soseki", loaded.first.author.name
    assert_equal ["Botchan"], soseki.books.map(&:title)
    assert_equal "Botchan", soseki.first_book.title

    # Composite primary key
    item = PgShelfItem.create(shelf_id: 1, book_id: book.id)
    assert_equal [1, book.id], item.pk
    assert_equal item, PgShelfItem[1, book.id]

    # Bulk update with booleans
    assert_equal 1, PgBook.where(sold: true).update(sold: false)
    assert_equal [false], PgBook.all.map(&:sold)

    book.destroy
    assert_nil PgBook[book.id]
  end

  def test_schema_problems_on_postgres
    assert_equal [], PgAuthor.schema_problems
    assert_equal [], PgBook.schema_problems
    assert_equal [], PgShelfItem.schema_problems

    problems = PgDrift.schema_problems
    assert_includes problems, "PostgresModelTest::PgDrift: pg_m_authors.name may not be null"
    assert_includes problems, "PostgresModelTest::PgDrift: pg_m_authors has no column ghost"
  end

  def test_joins_where_chain_finders_and_model_query_on_postgres
    soseki = PgAuthor.create(code: "soseki", name: "Natsume Soseki")
    dazai = PgAuthor.create(code: "dazai", name: "Osamu Dazai")
    orphan = PgAuthor.create(code: "orphan", name: "No Books")

    b1 = PgBook.create(title: "Botchan", author_code: soseki.code, sold: true, pages: 200)
    b2 = PgBook.create(title: "Kokoro", author_code: soseki.code, sold: true, pages: 320)
    PgBook.create(title: "No Longer Human", author_code: dazai.code, sold: false, pages: 180)

    joined = PgBook
      .joins(:author)
      .where(sold: true, pages: 150..)
      .where(pg_m_authors: { code: "soseki" })
      .distinct
      .order(pages: :desc)
      .limit(10)
      .all
    assert_equal [b2.id, b1.id], joined.map(&:id)

    assert_equal [orphan.code], PgAuthor.where.missing(:books).order(code: :asc).pluck(:code)
    assert_equal [dazai.code, soseki.code], PgAuthor.where.associated(:books).distinct.order(code: :asc).pluck(:code)
    assert_equal [dazai.code], PgAuthor.where.not(code: %w[soseki orphan]).ids
    assert_equal "Osamu Dazai", PgAuthor.find_sole_by(code: "dazai").name
    assert_equal "Kokoro", PgBook.order(pages: :desc).pick(:title)

    query = PgBook.from
      .joins(:author)
      .where(sold: true, pages: Spinoff::ARG..)
      .where(pg_m_authors: { code: Spinoff::ARG })
      .distinct
      .order(pages: :desc)
      .limit(10)
      .query
    assert_equal [b2.id], query.all(@db, 250, "soseki").map(&:id)
    assert_equal b2.id, query.first(@db, 250, "soseki").id
  end

  def test_validate_reports_all_errors_and_dependent_destroy
    bad = PgBook.new(title: nil, sold: true)
    refute bad.valid?
    assert_equal ["title is not present", "A sold book needs an author"], bad.errors.full_messages

    author = PgAuthor.create(code: "dazai", name: "Dazai")
    PgBook.create(title: "No Longer Human", author_code: "dazai", sold: true, pages: 170)
    PgBook.create(title: "The Setting Sun", author_code: "dazai", sold: true, pages: 180)
    author.destroy
    assert_nil PgAuthor["dazai"]
    assert_equal 0, PgBook.where(author_code: "dazai").count
  end

  def test_validation_helpers_and_uniqueness_on_postgres
    first = PgValidatedAuthor.create(code: "soseki", name: "Soseki")
    assert first.valid?

    dup = PgValidatedAuthor.new(code: "other", name: "SOSEKI")
    refute dup.valid?
    assert_equal ["has already been taken"], dup.errors.on(:name)

    blank = PgValidatedAuthor.new(code: "", name: "   ")
    refute blank.valid?
    assert_equal ["can't be blank"], blank.errors.on(:code)
    assert_equal ["can't be blank"], blank.errors.on(:name)
  end
end
