# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff/model"

module ModelQueryFixtures
  class Base < Spinoff::Model
    def self.db = ModelQueryFixtures.db
  end

  class Customer < Base
    table :customers
    column :id, :integer
    column :name, :string, null: false
    column :country, :string, null: false
    has_many :orders
  end

  class Product < Base
    table :products
    column :id, :integer
    column :name, :string, null: false
    column :category, :string, null: false
  end

  class LineItem < Base
    table :line_items
    column :id, :integer
    column :order_id, :integer, null: false
    column :product_id, :integer, null: false
    belongs_to :order
    belongs_to :product
  end

  class Order < Base
    table :orders
    column :id, :integer
    column :customer_id, :integer, null: false
    column :status, :string, null: false
    column :placed_at, :datetime, null: false
    belongs_to :customer
    has_many :line_items
  end

  class << self
    attr_accessor :db
  end
end

MODEL_QUERY_CLASSES = [
  ModelQueryFixtures::Base,
  ModelQueryFixtures::Customer,
  ModelQueryFixtures::Product,
  ModelQueryFixtures::LineItem,
  ModelQueryFixtures::Order
].freeze
MODEL_QUERY_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class ModelQueryTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    ModelQueryFixtures.db = @db
    MODEL_QUERY_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE customers (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, country TEXT NOT NULL);
      CREATE TABLE products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, category TEXT NOT NULL);
      CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, customer_id INTEGER NOT NULL, status TEXT NOT NULL, placed_at TEXT NOT NULL);
      CREATE TABLE line_items (id INTEGER PRIMARY KEY AUTOINCREMENT, order_id INTEGER NOT NULL, product_id INTEGER NOT NULL);
    SQL

    @now = Time.utc(2026, 12, 25, 12, 0, 0)
    @since = @now - 90 * 86_400

    @dk = ModelQueryFixtures::Customer.create(name: "Soren", country: "DK")
    @book = ModelQueryFixtures::Product.create(name: "Pickaxe", category: "Books")
    @o1 = ModelQueryFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 10 * 86_400)
    @o2 = ModelQueryFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 2 * 86_400)
    @o3 = ModelQueryFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 120 * 86_400)
    ModelQueryFixtures::LineItem.create(order_id: @o1.id, product_id: @book.id)
    ModelQueryFixtures::LineItem.create(order_id: @o2.id, product_id: @book.id)
    ModelQueryFixtures::LineItem.create(order_id: @o3.id, product_id: @book.id)
  end

  def teardown
    MODEL_QUERY_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def test_prebuilt_model_query_with_joins_and_arg_range
    query = ModelQueryFixtures::Order.from
      .joins(:customer, line_items: :product)
      .where(status: "paid", placed_at: Spinoff::ARG..)
      .where(customers: { country: "DK" })
      .where(products: { category: "Books" })
      .distinct
      .order(placed_at: :desc)
      .limit(10)
      .query

    rows = query.all(@db, @since)
    assert_equal [@o2.id, @o1.id], rows.map(&:id)
    assert_instance_of ModelQueryFixtures::Order, rows.first
    assert_equal @o2.id, query.first(@db, @since).id
    assert_equal 2, query.count(@db, @since)
    assert query.any?(@db, @since)
    refute query.empty?(@db, @since)
    assert query.empty?(@db, @now + 86_400)

    seen = []
    query.each(@db, @since) { |o| seen << o.id }
    assert_equal [@o2.id, @o1.id], seen
  end

  def test_model_query_preserves_eager_loading_and_list_args
    query = ModelQueryFixtures::Order.from
      .where(id: Spinoff::LIST)
      .includes(:customer)
      .order(id: :asc)
      .query

    loaded = query.all(@db, [@o1.id, @o2.id])
    assert_equal [@o1.id, @o2.id], loaded.map(&:id)
    assert_equal %w[Soren Soren], loaded.map { |o| o.customer.name }
    assert_equal [], query.all(@db, [])
  end

  def test_array_backed_loaded_records_support_update_refresh_and_delete
    query = ModelQueryFixtures::Order.from.where(id: Spinoff::ARG).query
    loaded = query.first(@db, @o1.id)
    assert_equal "paid", loaded.status
    refute loaded.changed?
    assert_equal [], loaded.changed_columns

    loaded.update(status: "refunded")
    assert_equal "refunded", ModelQueryFixtures::Order.find(@o1.id).status

    loaded.refresh
    assert_equal "refunded", loaded.status
    loaded.destroy
    assert_nil ModelQueryFixtures::Order[@o1.id]
  end
end
