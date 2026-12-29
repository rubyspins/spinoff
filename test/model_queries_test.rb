require "minitest/autorun"
require_relative "../lib/spinoff/model"

module ModelQueriesFixtures
  class Base < Spinoff::Model
    def self.db = ModelQueriesFixtures.db
  end

  class Tag < Base
    table :tags
    column :id, :integer
    column :name, :string, null: false
    many_to_many :articles, class_name: "Article", join_table: :article_tags,
      left_key: :tag_id, right_key: :article_id, order: :id
  end

  class Article < Base
    table :articles
    column :id, :integer
    column :title, :string, null: false
    column :status, :string, null: false, default: "draft"
    column :priority, :integer, null: false, default: 1
    column :score, :integer
    column :lock_version, :integer, null: false, default: 0

    enum :status, %i[draft open closed]
    enum :priority, { low: 0, normal: 1, high: 2 }
    optimistic_locking

    many_to_many :tags, class_name: "Tag", join_table: :article_tags,
      left_key: :article_id, right_key: :tag_id, order: :name

    def self.open_articles = where_enum(:status, :open)
  end

  class << self
    attr_accessor :db
  end
end

MODEL_QUERIES_CLASSES = [ModelQueriesFixtures::Base, ModelQueriesFixtures::Tag, ModelQueriesFixtures::Article].freeze
MODEL_QUERIES_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class ModelQueriesTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:", foreign_keys: true)
    ModelQueriesFixtures.db = @db
    MODEL_QUERIES_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE articles (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'draft',
        priority INTEGER NOT NULL DEFAULT 1,
        score INTEGER,
        lock_version INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE tags (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL UNIQUE
      );
      CREATE TABLE article_tags (
        article_id INTEGER NOT NULL REFERENCES articles(id) ON DELETE CASCADE,
        tag_id INTEGER NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
        PRIMARY KEY (article_id, tag_id)
      );
    SQL
  end

  def teardown
    MODEL_QUERIES_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def test_many_to_many_lazy_dataset_and_single_query_eager
    a1 = ModelQueriesFixtures::Article.create(title: "Alpha", status: :open, score: 10)
    a2 = ModelQueriesFixtures::Article.create(title: "Beta", status: :open, score: 20)
    a3 = ModelQueriesFixtures::Article.create(title: "Gamma", status: :draft, score: 30)

    t_ruby = ModelQueriesFixtures::Tag.create(name: "ruby")
    t_db = ModelQueriesFixtures::Tag.create(name: "db")
    t_perf = ModelQueriesFixtures::Tag.create(name: "perf")

    @db[:article_tags].import(%i[article_id tag_id], [
                                [a1.id, t_ruby.id],
                                [a1.id, t_db.id],
                                [a2.id, t_ruby.id],
                                [a2.id, t_perf.id]
                              ])

    # Lazy access & dataset
    assert_equal %w[db ruby], a1.tags.map { |t| t.name }
    assert_equal %w[ruby], a1.tags_dataset.where(name: "ruby").all.map { |t| t.name }
    assert_equal [], a3.tags
    assert_equal %w[Alpha Beta], t_ruby.articles.map { |a| a.title }

    # Eager loading runs exactly 2 queries total (1 for articles, 1 for all tags)
    query_count = 0
    sink = Object.new
    sink.define_singleton_method(:hello) { |_a, _b| }
    sink.define_singleton_method(:query_start) { |_id, _op, _cache, _src| query_count += 1 }
    sink.define_singleton_method(:query_finish) { |_rows, _outcome| }
    sink.define_singleton_method(:phase_start) { |_n| }
    sink.define_singleton_method(:phase_finish) { |_o| }
    sink.define_singleton_method(:transaction_start) { |_d, _s| }
    sink.define_singleton_method(:transaction_finish) { |_o| }

    @db.observer = sink
    loaded = ModelQueriesFixtures::Article.order(:id).eager(:tags).all
    assert_equal 2, query_count
    assert_equal [%w[db ruby], %w[perf ruby], []], loaded.map { |a| a.tags.map { |t| t.name } }
    assert_equal 2, query_count # accessing preloaded tags runs 0 extra queries
    @db.observer = nil
  end

  def test_optimistic_locking_update_and_destroy
    a = ModelQueriesFixtures::Article.create(title: "V0")
    assert_equal 0, a.lock_version

    copy1 = ModelQueriesFixtures::Article[a.id]
    copy2 = ModelQueriesFixtures::Article[a.id]

    copy1.update(title: "V1")
    assert_equal 1, copy1.lock_version
    assert_equal 1, ModelQueriesFixtures::Article[a.id].lock_version

    # Stale update raises StaleObject (which is a NoExistingObject)
    assert_raises(Spinoff::StaleObject) { copy2.update(title: "Conflict") }
    assert_equal "V1", ModelQueriesFixtures::Article[a.id].title

    # Stale destroy raises StaleObject
    assert_raises(Spinoff::StaleObject) { copy2.destroy }
    assert_equal 1, ModelQueriesFixtures::Article.count

    # Refreshing restores latest version and allows save + destroy
    copy2.refresh
    assert_equal 1, copy2.lock_version
    copy2.update(title: "V2")
    assert_equal 2, copy2.lock_version
    copy2.destroy
    assert_equal 0, ModelQueriesFixtures::Article.count
  end

  def test_enums_and_class_method_scopes
    a = ModelQueriesFixtures::Article.create(title: "One", status: :open, priority: :high)
    assert_equal "open", a.status
    assert_equal "high", a.priority
    assert_equal 2, a.stored(:priority)
    assert a.enum?(:status, :open)
    refute a.enum?(:status, :closed)
    assert a.enum?(:priority, :high)

    assert_equal({ "low" => 0, "normal" => 1, "high" => 2 }, ModelQueriesFixtures::Article.enum_values(:priority))
    assert_equal 2, ModelQueriesFixtures::Article.enum_value(:priority, :high)
    assert_equal [a.id], ModelQueriesFixtures::Article.open_articles.select_map(:id)
    assert_equal [a.id], ModelQueriesFixtures::Article.where_enum(:priority, :high).select_map(:id)

    # Bulk update via ModelDataset maps enum labels
    ModelQueriesFixtures::Article.where(id: a.id).update(priority: :low, status: :closed)
    reloaded = ModelQueriesFixtures::Article[a.id]
    assert_equal "low", reloaded.priority
    assert_equal 0, reloaded.stored(:priority)
    assert_equal "closed", reloaded.status

    # Invalid enum value fails validation cleanly
    bad = ModelQueriesFixtures::Article.new(title: "Bad", status: "bogus", priority: :unknown)
    refute bad.valid?
    assert_equal ["must be one of draft, open, closed"], bad.errors.on(:status)
    assert_equal ["must be one of low, normal, high"], bad.errors.on(:priority)
    assert_raises(Spinoff::ValidationFailed) { bad.save }
    assert_raises(ArgumentError) { a.enum?(:status, :nonexistent) }
  end

  def test_model_dataset_avg_last_and_paged_each_with_eager
    ModelQueriesFixtures::Article.create(title: "A", score: 10)
    a2 = ModelQueriesFixtures::Article.create(title: "B", score: 20)
    ModelQueriesFixtures::Article.create(title: "C", score: 30)
    t1 = ModelQueriesFixtures::Tag.create(name: "t1")
    @db[:article_tags].insert(article_id: a2.id, tag_id: t1.id)

    assert_in_delta 20.0, ModelQueriesFixtures::Article.dataset.avg(:score), 1e-9
    assert_equal "C", ModelQueriesFixtures::Article.order(:id).last.title
    assert_equal %w[C B], ModelQueriesFixtures::Article.order(:id).last(2).map { |a| a.title }

    seen = []
    ModelQueriesFixtures::Article.order(:id).eager(:tags).paged_each(rows_per_fetch: 2) do |a|
      seen << [a.title, a.tags.map { |t| t.name }]
    end
    assert_equal [["A", []], ["B", ["t1"]], ["C", []]], seen

    # Rows that tie on the order are not skipped: the primary key breaks the tie.
    4.times { |i| ModelQueriesFixtures::Article.create(title: "D#{i}", score: 10) }
    tied = []
    ModelQueriesFixtures::Article.order(:score).paged_each(rows_per_fetch: 2) { |a| tied << a.title }
    assert_equal %w[A D0 D1 D2 D3 B C], tied
  end

  def test_model_page_and_after
    article = ModelQueriesFixtures::Article
    5.times { |i| article.create(title: "A#{i}", score: 10 * (i / 2)) }
    tag = ModelQueriesFixtures::Tag.create(name: "t1")
    @db[:article_tags].insert(article_id: article.find_by(title: "A2").id, tag_id: tag.id)

    page = article.order(:score).eager(:tags).page(2, per: 2)
    assert_equal [["A2", ["t1"]], ["A3", []]], page.rows.map { |a| [a.title, a.tags.map { |t| t.name }] }
    assert_equal [1, 3, 5, 3], [page.previous_page, page.next_page, page.total, page.last_page]
    assert_equal %w[A0 A1], article.page(1, per: 2).rows.map { |a| a.title }
    assert_raises(ArgumentError) { article.page(0) }

    list = article.order(score: :desc, id: :asc)
    assert_equal %w[A3 A0 A1], list.after(article.find_by(title: "A2")).all.map { |a| a.title }
    assert_equal %w[A1], list.after(0, article.find_by(title: "A0").id).all.map { |a| a.title }
    assert_equal %w[A4], article.order(:id).after(article.find_by(title: "A3")).all.map { |a| a.title }
  end

  def test_model_after_refuses_an_order_the_record_cannot_answer
    article = ModelQueriesFixtures::Article
    record = article.create(title: "A", score: 1)
    error = assert_raises(ArgumentError) { article.order(:score).after(record) }
    assert_match(/primary key: add id/, error.message)
    error = assert_raises(ArgumentError) { article.joins(:tags).order(tags: :id).after(record) }
    assert_match(/columns of .*Article/, error.message)
  end
end
