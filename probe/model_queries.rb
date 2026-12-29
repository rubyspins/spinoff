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

  enum :status, %i[draft open closed]
  enum :priority, { low: 0, normal: 1, high: 2 }
  optimistic_locking

  many_to_many :tags, class_name: "MqTag", join_table: :article_tags,
    left_key: :article_id, right_key: :tag_id, order: :name

  def self.open_articles = where_enum(:status, :open)
end

class QueryCounter
  attr_reader :count

  def initialize = @count = 0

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
MQ_DB[:article_tags].import(%i[article_id tag_id], [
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

# page, after
model_page = MqArticle.order(:status).eager(:tags).page(1, per: 1)
show "model_page", [model_page.rows.map { |a| [a.title, a.tags.length] }, model_page.next_page, model_page.total]
show "model_after", MqArticle.order(:id).after(MqArticle.order(:id).first).all.map { |a| a.title }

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

# ActiveRecord-style associations, nested joins, distinct, WhereChain, finders, and ModelQuery.
MQ_DB.run(<<~SQL)
  CREATE TABLE customers (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, country TEXT NOT NULL);
  CREATE TABLE products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, category TEXT NOT NULL);
  CREATE TABLE orders (id INTEGER PRIMARY KEY AUTOINCREMENT, customer_id INTEGER NOT NULL, status TEXT NOT NULL, placed_at TEXT NOT NULL);
  CREATE TABLE line_items (id INTEGER PRIMARY KEY AUTOINCREMENT, order_id INTEGER NOT NULL, product_id INTEGER NOT NULL);
SQL

class Customer < MqBase
  table :customers
  column :id, :integer
  column :name, :string, null: false
  column :country, :string, null: false
  has_many :orders
end

class Product < MqBase
  table :products
  column :id, :integer
  column :name, :string, null: false
  column :category, :string, null: false
  has_many :line_items
end

class LineItem < MqBase
  table :line_items
  column :id, :integer
  column :order_id, :integer, null: false
  column :product_id, :integer, null: false
  belongs_to :order
  belongs_to :product
end

class Order < MqBase
  table :orders
  column :id, :integer
  column :customer_id, :integer, null: false
  column :status, :string, null: false
  column :placed_at, :datetime, null: false
  belongs_to :customer
  has_many :line_items
end

now = Time.utc(2026, 12, 25, 12, 0, 0)
since = now - 90 * 86_400
dk = Customer.create(name: "Soren", country: "DK")
us = Customer.create(name: "Alex", country: "US")
book = Product.create(name: "Pickaxe", category: "Books")
mug = Product.create(name: "Mug", category: "Home")
o1 = Order.create(customer_id: dk.id, status: "paid", placed_at: now - 10 * 86_400)
o2 = Order.create(customer_id: dk.id, status: "paid", placed_at: now - 2 * 86_400)
o3 = Order.create(customer_id: us.id, status: "paid", placed_at: now - 1 * 86_400)
o4 = Order.create(customer_id: dk.id, status: "paid", placed_at: now - 3 * 86_400)
LineItem.create(order_id: o1.id, product_id: book.id)
LineItem.create(order_id: o1.id, product_id: book.id)
LineItem.create(order_id: o2.id, product_id: book.id)
LineItem.create(order_id: o3.id, product_id: book.id)
LineItem.create(order_id: o4.id, product_id: mug.id)
Order.create(customer_id: dk.id, status: "pending", placed_at: now - 4 * 86_400)

dyn = Order
  .joins(:customer, line_items: :product)
  .where(status: "paid", placed_at: since..)
  .where(customers: { country: "DK" })
  .where(products: { category: "Books" })
  .distinct
  .order(placed_at: :desc)
  .limit(10)
  .all

MQ_RECENT = Order.from
  .joins(:customer, line_items: :product)
  .where(status: "paid", placed_at: Spinoff::ARG..)
  .where(customers: { country: "DK" })
  .where(products: { category: "Books" })
  .distinct
  .order(placed_at: :desc)
  .limit(10)
  .query

show "ar_joins", [dyn.map { |o| o.id }, MQ_RECENT.all(MQ_DB, since).map { |o| o.id }, MQ_RECENT.first(MQ_DB, since).id]
show "ar_chain", [
  Order.where.not(status: "paid").ids,
  Order.where.missing(:line_items).ids,
  Order.where.associated(:line_items).distinct.order(id: :asc).ids,
  Customer.find(dk.id).name,
  Customer.find_by(country: "US").name,
  Customer.find_sole_by(country: "US").name,
  Customer.order(name: :asc).pluck(:name),
  Customer.order(name: :desc).pick(:name),
  Customer.excluding(dk).ids,
  Customer.exists?(country: "DK")
]

# Commit hooks: after the outermost transaction, never after a rollback; and valid? before touch.
MQ_DB.run("CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, " \
          "created_at TEXT NOT NULL, updated_at TEXT NOT NULL)")
MQ_EVENTS = []

class MqNote < MqBase
  table :notes
  column :id, :integer
  column :title, :string, null: false
  column :created_at, :datetime, null: false
  column :updated_at, :datetime, null: false
  timestamps

  def after_create_commit = log("create")
  def after_update_commit = log("update")
  def after_destroy_commit = log("destroy")
  def after_commit = log("commit")
  def log(event) = MQ_EVENTS << "#{event} #{id} #{title} #{MQ_DB.in_transaction?}"
end

note = MqNote.new(title: "one")
show "valid_before_touch", note.valid?
MQ_DB.transaction do
  note.save
  MqNote.create(title: "two")
  MQ_EVENTS << "still inside"
end
MQ_DB.transaction(rollback: true) { note.update(title: "undone") }
note.refresh
note.update(title: "three")
note.destroy
show "commit_hooks", MQ_EVENTS

# Quiet-answer guards: same-table multi-join, self-join, left->inner upgrade, find arity,
# Model record in where, where(nil), exists?(id), and limit on update/delete.
MQ_DB.run(<<~SQL)
  CREATE TABLE mq_users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);
  CREATE TABLE mq_messages (id INTEGER PRIMARY KEY AUTOINCREMENT, sender_id INTEGER, recipient_id INTEGER, parent_id INTEGER, body TEXT);
  CREATE TABLE mq_mtags (id INTEGER PRIMARY KEY AUTOINCREMENT, mq_message_id INTEGER NOT NULL);
SQL

class MqUser < MqBase
  table :mq_users
  column :id, :integer
  column :name, :string, null: false
end

class MqMtag < MqBase
  table :mq_mtags
  column :id, :integer
  column :mq_message_id, :integer, null: false
end

class MqMessage < MqBase
  table :mq_messages
  column :id, :integer
  column :sender_id, :integer
  column :recipient_id, :integer
  column :parent_id, :integer
  column :body, :string
  belongs_to :sender, class_name: "MqUser"
  belongs_to :recipient, class_name: "MqUser"
  belongs_to :parent, class_name: "MqMessage"
  has_many :mq_mtags, class_name: "MqMtag", key: :mq_message_id
end

def expect_arg_error
  yield
  "no_error"
rescue ArgumentError
  "arg_error"
end

u1 = MqUser.create(name: "ann")
u2 = MqUser.create(name: "bob")
m1 = MqMessage.create(sender_id: u1.id, recipient_id: u2.id, body: "b")
m2 = MqMessage.create(sender_id: u2.id, recipient_id: u1.id, parent_id: m1.id, body: "a")
MqMessage.create(sender_id: nil, recipient_id: u1.id, body: "a")
MqMtag.create(mq_message_id: m1.id)
MqMtag.create(mq_message_id: m1.id)

show "quiet_guards", [
  expect_arg_error { MqMessage.joins(:sender, :recipient).ids },
  expect_arg_error { MqMessage.joins(:parent).ids },
  expect_arg_error { MqMessage.where.missing(:parent).ids },
  expect_arg_error { MqMessage.where.associated(:parent).ids },
  MqMessage.left_joins(:mq_mtags).joins(:mq_mtags).order(:id).ids,
  expect_arg_error { MqMessage.find([m1.id, m2.id]) },
  expect_arg_error { MqMessage.find(m1.id, m2.id) },
  expect_arg_error { MqMessage.where(sender_id: u1).ids },
  expect_arg_error { MqMessage.where(nil) },
  MqMessage.exists?(m1.id),
  MqMessage.exists?(999_999),
  expect_arg_error { MqMessage.limit(1).delete },
  expect_arg_error { MqMessage.limit(1).update(body: "q") },
  MqMessage.count
]

# Validate-all errors at once + dependent: :destroy (hooks, rollback, mutual cycle).
MQ_DB.run(<<~SQL)
  CREATE TABLE mq_posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, body TEXT NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
  CREATE TABLE mq_replies (id INTEGER PRIMARY KEY AUTOINCREMENT, post_id INTEGER NOT NULL, body TEXT NOT NULL);
  CREATE TABLE mq_bios (id INTEGER PRIMARY KEY AUTOINCREMENT, post_id INTEGER NOT NULL, label TEXT NOT NULL);
  CREATE TABLE mq_cyc_a (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);
  CREATE TABLE mq_cyc_b (id INTEGER PRIMARY KEY AUTOINCREMENT, cyc_a_id INTEGER NOT NULL);
SQL
MQ_DEP_EVENTS = []

class MqPost < MqBase
  table :mq_posts
  timestamps
  column :id, :integer
  column :title, :string, null: false
  column :body, :string, null: false
  column :created_at, :datetime, null: false
  column :updated_at, :datetime, null: false
  has_many :replies, class_name: "MqReply", key: :post_id, order: :id, dependent: :destroy
  has_one :bio, class_name: "MqBio", key: :post_id, dependent: :destroy

  def validate
    errors.add(:body, "can't be blank") if body.nil? || body.strip.empty?
  end

  def before_destroy = MQ_DEP_EVENTS << "post:before:#{id}"
  def after_destroy = MQ_DEP_EVENTS << "post:after:#{id}"
  def after_destroy_commit = MQ_DEP_EVENTS << "post:commit:#{id}"
end

class MqReply < MqBase
  table :mq_replies
  column :id, :integer
  column :post_id, :integer, null: false
  column :body, :string, null: false
  belongs_to :post, class_name: "MqPost"

  def validate
    errors.add(:post, "must exist") if post_id.nil?
    errors.add(:body, "can't be blank") if body.nil? || body.strip.empty?
  end

  def before_destroy = MQ_DEP_EVENTS << "reply:before:#{id}"
  def after_destroy = MQ_DEP_EVENTS << "reply:after:#{id}"
  def after_destroy_commit = MQ_DEP_EVENTS << "reply:commit:#{id}"
end

class MqBio < MqBase
  table :mq_bios
  column :id, :integer
  column :post_id, :integer, null: false
  column :label, :string, null: false
  def after_destroy = MQ_DEP_EVENTS << "bio:after:#{id}"
end

class MqCycA < MqBase
  table :mq_cyc_a
  column :id, :integer
  column :name, :string, null: false
  has_one :cyc_b, class_name: "MqCycB", key: :cyc_a_id, dependent: :destroy
end

class MqCycB < MqBase
  table :mq_cyc_b
  column :id, :integer
  column :cyc_a_id, :integer, null: false
  has_one :cyc_a, class_name: "MqCycA", key: :id, dependent: :destroy
end

bad_post = MqPost.new(title: nil, body: nil)
bad_post.valid?
bad_reply = MqReply.new(post_id: nil, body: nil)
bad_reply.valid?
show "validate_all", [bad_post.errors.full_messages, bad_reply.errors.full_messages]

p1 = MqPost.create(title: "T", body: "B")
MqReply.create(post_id: p1.id, body: "r1")
MqReply.create(post_id: p1.id, body: "r2")
MqBio.create(post_id: p1.id, label: "b1")
p1.destroy
ca = MqCycA.create(name: "loop")
MqCycB.create(cyc_a_id: ca.id)
ca.destroy
show "dep_destroy", [MqPost.count, MqReply.count, MqBio.count, MqCycA.count, MqCycB.count, MQ_DEP_EVENTS]

MQ_DB.close
