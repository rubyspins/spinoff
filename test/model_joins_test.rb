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
    has_many :orders
    has_one :profile
  end

  class Profile < Base
    table :profiles
    column :id, :integer
    column :customer_id, :integer, null: false
    column :tier, :string, null: false
    belongs_to :customer
  end

  class Product < Base
    table :products
    column :id, :integer
    column :name, :string, null: false
    column :category, :string, null: false
    has_many :line_items
  end

  class LineItem < Base
    table :line_items
    column :id, :integer
    column :order_id, :integer, null: false
    column :product_id, :integer, null: false
    column :quantity, :integer, null: false
    belongs_to :order
    belongs_to :product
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
    belongs_to :customer
    has_many :line_items
    many_to_many :tags, class_name: "Tag", join_table: :order_tags, left_key: :order_id, right_key: :tag_id
  end

  class << self
    attr_accessor :db
  end
end

MODEL_JOINS_CLASSES = [
  ModelJoinsFixtures::Base,
  ModelJoinsFixtures::Customer,
  ModelJoinsFixtures::Profile,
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
      CREATE TABLE profiles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        customer_id INTEGER NOT NULL REFERENCES customers(id),
        tier TEXT NOT NULL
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

  def test_rails8_where_chain_not_associated_and_missing
    assert_equal [@o_pending.id], ModelJoinsFixtures::Order.where.not(status: "paid").ids
    assert_equal [@o_empty.id], ModelJoinsFixtures::Order.where.missing(:line_items).ids
    associated_ids = ModelJoinsFixtures::Order.where.associated(:line_items).distinct.order(id: :asc).ids
    assert_equal [@o1.id, @o2.id, @o_old.id, @o_pending.id, @o_us.id, @o_mug.id], associated_ids
  end

  def test_rails8_finders_pluck_pick_sole_excluding_includes_and_find_each
    assert_equal @dk.id, ModelJoinsFixtures::Customer.find(@dk.id).id
    assert_raises(Spinoff::NoExistingObject) { ModelJoinsFixtures::Customer.find(99_999) }

    assert_equal @us.id, ModelJoinsFixtures::Customer.find_by(country: "US").id
    assert_nil ModelJoinsFixtures::Customer.find_by(country: "JP")
    assert_equal @us.id, ModelJoinsFixtures::Customer.find_by!(country: "US").id
    assert_raises(Spinoff::NoExistingObject) { ModelJoinsFixtures::Customer.find_by!(country: "JP") }

    assert_equal @us.id, ModelJoinsFixtures::Customer.where(country: "US").sole.id
    assert_equal @us.id, ModelJoinsFixtures::Customer.find_sole_by(country: "US").id
    assert_raises(Spinoff::NoExistingObject) { ModelJoinsFixtures::Customer.where(country: "JP").sole }
    assert_raises(Spinoff::SoleRecordExceeded) { ModelJoinsFixtures::Customer.sole }

    assert ModelJoinsFixtures::Customer.exists?(country: "DK")
    refute ModelJoinsFixtures::Customer.exists?(country: "JP")
    assert ModelJoinsFixtures::Customer.where(country: "DK").exists?

    assert_equal %w[Alex Soren], ModelJoinsFixtures::Customer.order(name: :asc).pluck(:name)
    assert_equal [[@us.id, "Alex"], [@dk.id, "Soren"]], ModelJoinsFixtures::Customer.order(name: :asc).pluck(:id, :name)
    assert_equal "Soren", ModelJoinsFixtures::Customer.order(name: :desc).pick(:name)
    assert_equal [@dk.id, "Soren"], ModelJoinsFixtures::Customer.order(name: :desc).pick(:id, :name)

    assert_equal [@us.id], ModelJoinsFixtures::Customer.excluding(@dk).ids
    assert_equal [@o2.id], ModelJoinsFixtures::Order.where(id: [@o1.id, @o2.id]).excluding(@o1).ids

    loaded = ModelJoinsFixtures::Order.where(id: @o1.id).includes(:customer, :line_items).to_a
    assert_equal "Soren", loaded.first.customer.name
    assert_equal 2, loaded.first.line_items.length

    seen = []
    ModelJoinsFixtures::Order.find_each(batch_size: 2) { |o| seen << o.id }
    assert_equal ModelJoinsFixtures::Order.order(id: :asc).ids, seen
  end

  def test_has_one_association_and_join
    profile = ModelJoinsFixtures::Profile.create(customer_id: @dk.id, tier: "gold")
    assert_equal profile.id, @dk.profile.id
    assert_nil @us.profile
    assert_equal [@dk.id], ModelJoinsFixtures::Customer.joins(:profile).where(profiles: { tier: "gold" }).ids
  end
end
