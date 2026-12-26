# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff/model"

module QuietAnswersFixtures
  class Base < Spinoff::Model
    def self.db = QuietAnswersFixtures.db
  end

  class User < Base
    table :users
    column :id, :integer
    column :name, :string, null: false
  end

  class Tag < Base
    table :tags
    column :id, :integer
    column :message_id, :integer, null: false
    column :label, :string
  end

  class Message < Base
    table :messages
    column :id, :integer
    column :sender_id, :integer
    column :recipient_id, :integer
    column :parent_id, :integer
    column :body, :string
    belongs_to :sender, class_name: "User"
    belongs_to :recipient, class_name: "User"
    belongs_to :parent, class_name: "Message"
    has_many :tags
  end

  class << self
    attr_accessor :db
  end
end

QUIET_ANSWERS_CLASSES = [
  QuietAnswersFixtures::Base,
  QuietAnswersFixtures::User,
  QuietAnswersFixtures::Tag,
  QuietAnswersFixtures::Message
].freeze
QUIET_ANSWERS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class QuietAnswersTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    QuietAnswersFixtures.db = @db
    QUIET_ANSWERS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);
      CREATE TABLE messages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sender_id INTEGER,
        recipient_id INTEGER,
        parent_id INTEGER,
        body TEXT
      );
      CREATE TABLE tags (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id INTEGER NOT NULL,
        label TEXT
      );
    SQL

    @ann = QuietAnswersFixtures::User.create(name: "ann")
    @bob = QuietAnswersFixtures::User.create(name: "bob")
    @m1 = QuietAnswersFixtures::Message.create(sender_id: @ann.id, recipient_id: @bob.id, body: "b")
    @m2 = QuietAnswersFixtures::Message.create(sender_id: @bob.id, recipient_id: @ann.id, parent_id: @m1.id, body: "a")
    @m3 = QuietAnswersFixtures::Message.create(sender_id: nil, recipient_id: @ann.id, body: "a")
    QuietAnswersFixtures::Tag.create(message_id: @m1.id, label: "x")
    QuietAnswersFixtures::Tag.create(message_id: @m1.id, label: "y")
  end

  def teardown
    QUIET_ANSWERS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def test_two_associations_to_same_table_refuses_with_both_names
    err = assert_raises(ArgumentError) do
      QuietAnswersFixtures::Message.joins(:sender, :recipient).ids
    end
    assert_includes err.message, "sender"
    assert_includes err.message, "recipient"

    err2 = assert_raises(ArgumentError) do
      QuietAnswersFixtures::Message.joins(:sender).where.missing(:recipient).ids
    end
    assert_includes err2.message, "sender"
    assert_includes err2.message, "recipient"
  end

  def test_same_association_joined_twice_remains_idempotent
    assert_equal [@m1.id, @m2.id], QuietAnswersFixtures::Message.joins(:sender).joins(:sender).order(:id).ids
    assert_equal [@m1.id, @m1.id, @m2.id, @m3.id],
      QuietAnswersFixtures::Message.left_joins(:tags).left_joins(:tags).order(:id).ids
  end

  def test_self_join_and_where_missing_associated_refuse
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.joins(:parent).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.left_joins(:parent).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where.missing(:parent).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where.associated(:parent).ids }
  end

  def test_left_join_then_inner_join_same_association_applies_inner_join
    assert_equal [@m1.id, @m1.id], QuietAnswersFixtures::Message.left_joins(:tags).joins(:tags).order(:id).ids
    assert_equal [@m1.id, @m1.id], QuietAnswersFixtures::Message.joins(:tags).left_joins(:tags).order(:id).ids
  end

  def test_find_refuses_array_or_multiple_ids_for_single_pk
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.find([@m1.id, @m2.id]) }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.find(@m1.id, @m2.id) }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message[[@m1.id, @m2.id]] }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message[@m1.id, @m2.id] }
    assert_equal @m1.id, QuietAnswersFixtures::Message.find(@m1.id).id
  end

  def test_where_refuses_model_record_as_value
    err = assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where(sender_id: @ann).ids }
    assert_includes err.message, "id"

    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where(sender: @ann).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where(sender_id: [@ann, @bob]).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where(users: { id: @ann }).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where.not(sender_id: @ann).ids }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where("sender_id = ?", @ann).ids }
  end

  def test_where_nil_refuses_while_no_arg_where_starts_chain
    assert_kind_of Spinoff::ModelWhereChain, QuietAnswersFixtures::Message.where
    assert_kind_of Spinoff::ModelWhereChain, QuietAnswersFixtures::Message.dataset.where
    assert_kind_of Spinoff::WhereChain, @db[:messages].where

    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.where(nil) }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.dataset.where(nil) }
    assert_raises(ArgumentError) { @db[:messages].where(nil) }
  end

  def test_exists_accepts_primary_key_id_or_conditions
    assert QuietAnswersFixtures::Message.exists?(@m1.id)
    refute QuietAnswersFixtures::Message.exists?(999_999)
    refute QuietAnswersFixtures::Message.exists?(nil)
    refute QuietAnswersFixtures::Message.exists?(false)
    assert QuietAnswersFixtures::Message.exists?(body: "b")
    assert QuietAnswersFixtures::Message.exists?("body = ?", "b")
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.exists?(@m1) }
  end

  def test_update_and_delete_refuse_limit_and_offset
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.limit(1).delete }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.offset(1).delete }
    assert_raises(ArgumentError) { QuietAnswersFixtures::Message.order(:id).limit(1).update(body: "q") }
    assert_raises(ArgumentError) { @db[:messages].limit(1).delete }
    assert_raises(ArgumentError) { @db[:messages].offset(1).update(body: "q") }
    assert_equal 3, QuietAnswersFixtures::Message.count
    assert_equal %w[b a a], QuietAnswersFixtures::Message.order(:id).pluck(:body)
  end
end
