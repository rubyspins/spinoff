# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff/model"

module ModelJoinsFixtures
  class Base < Spinoff::Model
    def self.db = ModelJoinsFixtures.db
  end

  class Customer < Base
    table :customers
    column :id, :integer
    column :name, :string, null: false
    column :country, :string, null: false
    column :status, :string, null: false, default: "active" # intentionally shares name with orders.status
    one_to_many :orders, class_name: "Order", key: :customer_id
  end

  class Product < Base
    table :products
    column :id, :integer
    column :name, :string, null: false
    column :category, :string, null: false
    one_to_many :line_items, class_name: "LineItem", key: :product_id
  end

  class LineItem < Base
    table :line_items
    column :id, :integer
    column :order_id, :integer, null: false
    column :product_id, :integer, null: false
    column :quantity, :integer, null: false
    many_to_one :order, class_name: "Order", key: :order_id
    many_to_one :product, class_name: "Product", key: :product_id
  end

  class Tag < Base
    table :tags
    column :id, :integer
    column :name, :string, null: false
  end

  class Order < Base
    table :orders
    column :id, :integer
    column :customer_id, :integer, null: false
    column :status, :string, null: false
    column :placed_at, :datetime, null: false
    enum :status, [:pending, :paid, :cancelled]
    many_to_one :customer, class_name: "Customer", key: :customer_id
    one_to_many :line_items, class_name: "LineItem", key: :order_id
    many_to_many :tags, class_name: "Tag", join_table: :order_tags, left_key: :order_id, right_key: :tag_id
  end

  class << self
    attr_accessor :db
  end
end

MODEL_JOINS_CLASSES = [
  ModelJoinsFixtures::Base,
  ModelJoinsFixtures::Customer,
  ModelJoinsFixtures::Product,
  ModelJoinsFixtures::LineItem,
  ModelJoinsFixtures::Tag,
  ModelJoinsFixtures::Order
].freeze
MODEL_JOINS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class ModelJoinsTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    ModelJoinsFixtures.db = @db
    MODEL_JOINS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE customers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        country TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'active'
      );
      CREATE TABLE products (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        category TEXT NOT NULL
      );
      CREATE TABLE orders (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER NOT NULL REFERENCES customers(id),
        status TEXT NOT NULL,
        placed_at TEXT NOT NULL
      );
      CREATE TABLE line_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        order_id INTEGER NOT NULL REFERENCES orders(id),
        product_id INTEGER NOT NULL REFERENCES products(id),
        quantity INTEGER NOT NULL
      );
      CREATE TABLE tags (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL
      );
      CREATE TABLE order_tags (
        order_id INTEGER NOT NULL REFERENCES orders(id),
        tag_id INTEGER NOT NULL REFERENCES tags(id)
      );
    SQL

    @now = Time.utc(2026, 12, 25, 12, 0, 0)
    @since = @now - 90 * 86_400

    @dk = ModelJoinsFixtures::Customer.create(name: "Soren", country: "DK")
    @us = ModelJoinsFixtures::Customer.create(name: "Alex", country: "US")

    @book1 = ModelJoinsFixtures::Product.create(name: "Pickaxe", category: "Books")
    @book2 = ModelJoinsFixtures::Product.create(name: "POODR", category: "Books")
    @mug = ModelJoinsFixtures::Product.create(name: "Mug", category: "Home")

    # Matches (2 books -> requires distinct)
    @o1 = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 10 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o1.id, product_id: @book1.id, quantity: 1)
    ModelJoinsFixtures::LineItem.create(order_id: @o1.id, product_id: @book2.id, quantity: 1)

    # Matches (more recent)
    @o2 = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 2 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o2.id, product_id: @book1.id, quantity: 2)

    # Too old (> 90 days)
    @o_old = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 120 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o_old.id, product_id: @book1.id, quantity: 1)

    # Wrong status
    @o_pending = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "pending", placed_at: @now - 1 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o_pending.id, product_id: @book1.id, quantity: 1)

    # Wrong country
    @o_us = ModelJoinsFixtures::Order.create(customer_id: @us.id, status: "paid", placed_at: @now - 1 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o_us.id, product_id: @book1.id, quantity: 1)

    # Wrong category
    @o_mug = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 1 * 86_400)
    ModelJoinsFixtures::LineItem.create(order_id: @o_mug.id, product_id: @mug.id, quantity: 1)

    # Order with no line items
    @o_empty = ModelJoinsFixtures::Order.create(customer_id: @dk.id, status: "paid", placed_at: @now - 3 * 86_400)
  end

  def teardown
    MODEL_JOINS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def test_keynote_query_shape_with_branching_nested_joins_distinct_and_direction_order
    results = ModelJoinsFixtures::Order
      .joins(:customer, line_items: :product)
      .where(status: "paid", placed_at: @since..)
      .where(customers: { country: "DK" })
      .where(products: { category: "Books" })
      .distinct
      .order(placed_at: :desc)
      .limit(10)
      .all

    assert_equal [@o2.id, @o1.id], results.map(&:id)
    assert_instance_of ModelJoinsFixtures::Order, results.first
    assert_equal @dk.id, results.first.customer_id
    assert_equal "paid", results.first.status
  end

  def test_where_before_joins_qualifies_ambiguous_columns
    # Both customers and orders have a status column; order of chaining must not matter.
    results = ModelJoinsFixtures::Order
      .where(status: :paid)
      .joins(:customer)
      .where(customers: { country: "US" })
      .all
    assert_equal [@o_us.id], results.map(&:id)
  end

  def test_left_joins_and_left_outer_joins_keep_unmatched_records
    unmatched = ModelJoinsFixtures::Order
      .left_joins(:line_items)
      .where(line_items: { id: nil })
      .all
    assert_equal [@o_empty.id], unmatched.map(&:id)

    unmatched2 = ModelJoinsFixtures::Order
      .left_outer_joins(:line_items)
      .where(line_items: { id: nil })
      .all
    assert_equal [@o_empty.id], unmatched2.map(&:id)
  end

  def test_many_to_many_joins_and_deduplicated_joins
    tag = ModelJoinsFixtures::Tag.create(name: "vip")
    @db[:order_tags].insert(order_id: @o2.id, tag_id: tag.id)

    found = ModelJoinsFixtures::Order
      .joins(:tags)
      .joins(:tags)
      .where(tags: { name: "vip" })
      .all
    assert_equal [@o2.id], found.map(&:id)
  end

  def test_unknown_association_or_empty_joins_raises
    assert_raises(ArgumentError) { ModelJoinsFixtures::Order.joins(:nope) }
    assert_raises(ArgumentError) { ModelJoinsFixtures::Order.joins }
  end
end
