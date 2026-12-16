# frozen_string_literal: true

# FFI parity probe for model features: many_to_many (+ eager loading), optimistic_locking,
# enums, and ModelDataset avg/last/paged_each.
require_relative "../lib/spinoff/model"

path = ARGV.fetch(0, "build/model_queries.db")
File.delete(path) if File.exist?(path)
MQ_DB = Spinoff.sqlite(path, foreign_keys: true)
MQ_DB.run(<<~SQL)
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

class MqBase < Spinoff::Model
  def self.db = MQ_DB
end

class MqTag < MqBase
  table :tags
  column :id, :integer
  column :name, :string, null: false
  many_to_many :articles, class_name: "MqArticle", join_table: :article_tags,
                          left_key: :tag_id, right_key: :article_id, order: :id
end

class MqArticle < MqBase
  table :articles
  column :id, :integer
  column :title, :string, null: false
  column :status, :string, null: false, default: "draft"
  column :priority, :integer, null: false, default: 1
  column :score, :integer
  column :lock_version, :integer, null: false, default: 0

  enum :status, [:draft, :open, :closed]
  enum :priority, { low: 0, normal: 1, high: 2 }
  optimistic_locking

  many_to_many :tags, class_name: "MqTag", join_table: :article_tags,
                      left_key: :article_id, right_key: :tag_id, order: :name

  def self.open_articles = where_enum(:status, :open)
end

class QueryCounter
  attr_reader :count

  def initialize
    @count = 0
  end

  def hello(_a, _b) = nil
  def query_start(_id, _op, _cache, _src) = (@count += 1)
  def query_finish(_rows, _outcome) = nil
  def phase_start(_n) = nil
  def phase_finish(_o) = nil
  def transaction_start(_d, _s) = nil
  def transaction_finish(_o) = nil
end

def show(label, value) = puts("#{label}: #{value.inspect}")

a1 = MqArticle.create(title: "Alpha", status: :open, priority: :high, score: 10)
a2 = MqArticle.create(title: "Beta", status: :open, priority: :normal, score: 20)
a3 = MqArticle.create(title: "Gamma", status: :draft, priority: :low, score: 30)

t_ruby = MqTag.create(name: "ruby")
t_db = MqTag.create(name: "db")
t_perf = MqTag.create(name: "perf")
MQ_DB[:article_tags].import([:article_id, :tag_id], [
  [a1.id, t_ruby.id], [a1.id, t_db.id], [a2.id, t_ruby.id], [a2.id, t_perf.id]
])

# many_to_many lazy, dataset, reverse, and single-query eager
show "m2m_lazy", [a1.tags.map { |t| t.name }, a3.tags.map { |t| t.name }]
show "m2m_ds", a1.tags_dataset.where(name: "ruby").all.map { |t| t.name }
show "m2m_rev", t_ruby.articles.map { |a| a.title }

counter = QueryCounter.new
MQ_DB.observer = counter
eager_list = MqArticle.order(:id).eager(:tags).all
q_after_load = counter.count
eager_tags = eager_list.map { |a| a.tags.map { |t| t.name } }
q_after_read = counter.count
MQ_DB.observer = nil
show "m2m_eager", [q_after_load, q_after_read, eager_tags]

# enums & class-method scopes
show "enums", [a1.status, a1.priority, a1.stored(:priority), a1.enum?(:status, :open), a1.enum?(:status, :closed)]
show "enum_scope", MqArticle.open_articles.order(:id).select_map(:title)
show "enum_where", MqArticle.where_enum(:priority, :high).select_map(:title)
bad = MqArticle.new(title: "Bad", status: "nope", priority: :nope)
show "enum_invalid", [bad.valid?, bad.errors.on(:status), bad.errors.on(:priority)]

# ModelDataset avg, last, paged_each
show "model_avg_last", [MqArticle.dataset.avg(:score), MqArticle.order(:id).last.title, MqArticle.order(:id).last(2).map { |a| a.title }]
paged = []
MqArticle.order(:id).eager(:tags).paged_each(rows_per_fetch: 2) { |a| paged << [a.title, a.tags.map { |t| t.name }] }
MqArticle.order(:status).paged_each(rows_per_fetch: 1) { |a| paged << [a.title, []] }
show "model_paged", paged

# optimistic_locking
c1 = MqArticle[a1.id]
c2 = MqArticle[a1.id]
c1.update(title: "Alpha v1")
stale_up = begin
  c2.update(title: "Stale")
  "ok"
rescue Spinoff::StaleObject
  "stale_update"
end
stale_del = begin
  c2.destroy
  "ok"
rescue Spinoff::StaleObject
  "stale_destroy"
end
c2.refresh
c2.update(title: "Alpha v2")
show "opt_lock", [c1.lock_version, stale_up, stale_del, c2.lock_version, MqArticle[a1.id].title]

MQ_DB.close
