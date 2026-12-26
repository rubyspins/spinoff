# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff/model"

module ModelAdditionsFixtures
  class Base < Spinoff::Model
    def self.db = ModelAdditionsFixtures.db
  end

  class Article < Base
    table :articles
    timestamps
    column :id, :integer
    column :title, :string, null: false, limit: 20
    column :body, :string, null: false
    column :pages, :integer
    column :status, :string, null: false, default: "draft"
    column :created_at, :datetime, null: false
    column :updated_at, :datetime, null: false
    enum :status, [:draft, :published]
    has_many :comments, dependent: :destroy, order: :id
    has_one :summary, dependent: :destroy

    def validate
      errors.add(:body, "can't be blank") if body.nil? || body.strip.empty?
      errors.add(:pages, "must be positive") if pages.is_a?(Integer) && pages < 1
      errors.add(:base, "published articles need pages") if status == "published" && pages.nil?
    end

    def before_destroy = ModelAdditionsFixtures.events << "article:before_destroy:#{id}"
    def after_destroy = ModelAdditionsFixtures.events << "article:after_destroy:#{id}"
    def after_destroy_commit = ModelAdditionsFixtures.events << "article:after_destroy_commit:#{id}"
  end

  class Comment < Base
    table :comments
    column :id, :integer
    column :article_id, :integer, null: false
    column :body, :string, null: false
    belongs_to :article

    def validate
      errors.add(:article, "must exist") if article_id.nil?
      errors.add(:body, "can't be blank") if body.nil? || body.strip.empty?
    end

    def before_destroy
      ModelAdditionsFixtures.events << "comment:before_destroy:#{id}"
      raise RuntimeError, "veto comment destroy" if body == "veto"
    end

    def after_destroy = ModelAdditionsFixtures.events << "comment:after_destroy:#{id}"
    def after_destroy_commit = ModelAdditionsFixtures.events << "comment:after_destroy_commit:#{id}"
  end

  class Summary < Base
    table :summaries
    column :id, :integer
    column :article_id, :integer, null: false
    column :text, :string, null: false
    belongs_to :article

    def before_destroy = ModelAdditionsFixtures.events << "summary:before_destroy:#{id}"
    def after_destroy = ModelAdditionsFixtures.events << "summary:after_destroy:#{id}"
    def after_destroy_commit = ModelAdditionsFixtures.events << "summary:after_destroy_commit:#{id}"
  end

  class NodeA < Base
    table :node_as
    column :id, :integer
    column :name, :string, null: false
    has_one :node_b, class_name: "NodeB", key: :node_a_id, dependent: :destroy
    def after_destroy = ModelAdditionsFixtures.events << "node_a:after_destroy:#{id}"
  end

  class NodeB < Base
    table :node_bs
    column :id, :integer
    column :node_a_id, :integer, null: false
    has_one :node_a, class_name: "NodeA", key: :id, dependent: :destroy
    def after_destroy = ModelAdditionsFixtures.events << "node_b:after_destroy:#{id}"
  end

  class << self
    attr_accessor :db, :events
  end
end

MODEL_ADDITIONS_CLASSES = [
  ModelAdditionsFixtures::Base,
  ModelAdditionsFixtures::Article,
  ModelAdditionsFixtures::Comment,
  ModelAdditionsFixtures::Summary,
  ModelAdditionsFixtures::NodeA,
  ModelAdditionsFixtures::NodeB
].freeze
MODEL_ADDITIONS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class ModelAdditionsTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    ModelAdditionsFixtures.db = @db
    ModelAdditionsFixtures.events = []
    MODEL_ADDITIONS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE articles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        body TEXT NOT NULL,
        pages INTEGER,
        status TEXT NOT NULL DEFAULT 'draft',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
      CREATE TABLE comments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        article_id INTEGER NOT NULL REFERENCES articles(id),
        body TEXT NOT NULL
      );
      CREATE TABLE summaries (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        article_id INTEGER NOT NULL REFERENCES articles(id),
        text TEXT NOT NULL
      );
      CREATE TABLE node_as (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL
      );
      CREATE TABLE node_bs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        node_a_id INTEGER NOT NULL
      );
    SQL
  end

  def teardown
    MODEL_ADDITIONS_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def test_valid_reports_all_errors_at_once_with_nil_safe_rules_and_timestamps
    article = ModelAdditionsFixtures::Article.new(title: nil, body: nil, pages: 0, status: :published)
    refute article.valid?
    # Column checks and custom validate errors both appear; managed timestamps are skipped;
    # body's generic "is not present" is suppressed because validate added "can't be blank".
    assert_equal ["is not present"], article.errors.on(:title)
    assert_equal ["can't be blank"], article.errors.on(:body)
    assert_equal ["must be positive"], article.errors.on(:pages)
    assert_empty article.errors.on(:created_at)
    assert_empty article.errors.on(:updated_at)

    # Rule reading nil pages works cleanly alongside enum and column errors.
    bad_enum = ModelAdditionsFixtures::Article.new(title: "a" * 21, body: "", pages: nil, status: "bogus")
    refute bad_enum.valid?
    assert_equal ["is longer than 20 characters"], bad_enum.errors.on(:title)
    assert_equal ["must be one of draft, published"], bad_enum.errors.on(:status)
    assert_equal ["can't be blank"], bad_enum.errors.on(:body)

    # Belongs-to validation message replaces generic foreign_key "is not present".
    comment = ModelAdditionsFixtures::Comment.new(article_id: nil, body: nil)
    refute comment.valid?
    assert_equal ["article must exist", "body can't be blank"], comment.errors.full_messages
    assert_empty comment.errors.on(:article_id)
  end

  def test_dependent_destroy_runs_hooks_in_order_and_commits_together
    article = ModelAdditionsFixtures::Article.create(title: "Hi", body: "Text", pages: 5)
    c1 = ModelAdditionsFixtures::Comment.create(article_id: article.id, body: "first")
    c2 = ModelAdditionsFixtures::Comment.create(article_id: article.id, body: "second")
    s1 = ModelAdditionsFixtures::Summary.create(article_id: article.id, text: "short")

    article.destroy

    assert_equal 0, ModelAdditionsFixtures::Article.count
    assert_equal 0, ModelAdditionsFixtures::Comment.count
    assert_equal 0, ModelAdditionsFixtures::Summary.count
    assert_equal [
      "article:before_destroy:#{article.id}",
      "comment:before_destroy:#{c1.id}",
      "comment:after_destroy:#{c1.id}",
      "comment:before_destroy:#{c2.id}",
      "comment:after_destroy:#{c2.id}",
      "summary:before_destroy:#{s1.id}",
      "summary:after_destroy:#{s1.id}",
      "article:after_destroy:#{article.id}",
      "comment:after_destroy_commit:#{c1.id}",
      "comment:after_destroy_commit:#{c2.id}",
      "summary:after_destroy_commit:#{s1.id}",
      "article:after_destroy_commit:#{article.id}"
    ], ModelAdditionsFixtures.events
  end

  def test_dependent_destroy_rolls_back_on_child_error_and_delete_leaves_children
    article = ModelAdditionsFixtures::Article.create(title: "Hi", body: "Text", pages: 5)
    ModelAdditionsFixtures::Comment.create(article_id: article.id, body: "ok")
    ModelAdditionsFixtures::Comment.create(article_id: article.id, body: "veto")

    assert_raises(RuntimeError) { article.destroy }
    assert_equal 1, ModelAdditionsFixtures::Article.count
    assert_equal 2, ModelAdditionsFixtures::Comment.count
    refute ModelAdditionsFixtures.events.any? { |e| e.include?("after_destroy_commit") }

    # delete skips hooks and leaves children untouched (disable FK check to verify delete doesn't touch comments).
    @db.without_foreign_keys { article.delete }
    assert_equal 0, ModelAdditionsFixtures::Article.count
    assert_equal 2, ModelAdditionsFixtures::Comment.count
  end

  def test_dependent_destroy_handles_mutual_cycle_without_looping
    a = ModelAdditionsFixtures::NodeA.create(name: "root")
    b = ModelAdditionsFixtures::NodeB.create(node_a_id: a.id)

    a.destroy

    assert_equal 0, ModelAdditionsFixtures::NodeA.count
    assert_equal 0, ModelAdditionsFixtures::NodeB.count
    assert_equal ["node_b:after_destroy:#{b.id}", "node_a:after_destroy:#{a.id}"], ModelAdditionsFixtures.events
  end

  def test_dependent_validation_refuses_unsupported_options_and_belongs_to
    before = Spinoff::Model.subclasses_seen.length
    begin
      assert_raises(ArgumentError) do
        Class.new(ModelAdditionsFixtures::Base) do
          table :articles
          has_many :comments, dependent: :delete_all
        end
      end
      assert_raises(ArgumentError) do
        Class.new(ModelAdditionsFixtures::Base) do
          table :articles
          has_one :summary, dependent: :nullify
        end
      end
      assert_raises(ArgumentError) do
        Class.new(ModelAdditionsFixtures::Base) do
          table :comments
          belongs_to :article, dependent: :destroy
        end
      end
      assert_raises(ArgumentError) do
        Class.new(ModelAdditionsFixtures::Base) do
          table :comments
          many_to_one :article, class_name: "Article", dependent: :destroy
        end
      end
    ensure
      Spinoff::Model.subclasses_seen.slice!(before..)
    end
  end
end
