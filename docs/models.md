# Models

Rows as objects, shaped like `Sequel::Model`. Opt-in: `require "spinoff/model"`.

```ruby
class Record < Spinoff::Model
  def self.db = DB           # once, in a base class of the app's own
end

class Book < Record
  table :books
  timestamps                 # fills created_at and updated_at
  column :id, :integer
  column :title, :string, null: false, limit: 100
  column :author_code, :string
  column :sold, :boolean, null: false, default: false
  column :tags, :json
  column :created_at, :datetime, null: false
  column :updated_at, :datetime, null: false
  many_to_one :author, class_name: "Author", key: :author_code
  one_to_many :reviews, class_name: "Review", key: :book_id, reverse_order: :id

  def validate
    errors.add(:title, "is taken") if title == "Untitled"
  end
end
```

Sequel reads the columns from the database when the class loads. A native binary cannot add
methods by then, so the class names its columns, and Spinel turns each `column` into a reader and a
writer when it compiles. Have a test keep the two in step:

```ruby
assert_empty Spinoff::Model.problems   # "Book: books has no column tags", ...
```

Types are `:integer`, `:string` (255 characters, or `limit:`), `:text`, `:float`, `:boolean`,
`:date`, `:datetime` (a `Time`) and `:json`, and on PostgreSQL `:text_array` and `:integer_array`
(an Array). A `uuid` column is a `:string`. Arguments of the macros have to be literals.

## Reading

```ruby
Book[1]                                  # or nil; Book.find(1) / with_pk! raises NoExistingObject
Book.find_by(title: "Botchan")           # or find_by!, first, sole, find_sole_by
Book.where(sold: true).order(title: :asc).limit(20).all
Book.where.not(sold: true).pluck(:id, :title)
Book.where.missing(:reviews).ids
Book.order(:id).includes(:author, :reviews).all   # one query per association (alias: eager, preload)
Book.where(sold: true).select(:id)       # a plain Dataset of rows, as for where(id: ...)
book.author, book.reviews, book.reviews_dataset.count
```

Associations can also be declared with ActiveRecord names (`belongs_to`, `has_many`, `has_one`),
which infer `class_name` and `foreign_key` from the name, and joined directly on the model.
Pair with [`spin-span`](https://github.com/rubyspins/spin-span) (`include SpinSpan` / `SpinSpan[90].days.ago`)
for readable time ranges without monkey-patching `Integer`:

```ruby
require "spin_span"

class Order < Record
  extend SpinSpan

  table :orders
  column :id, :integer
  column :customer_id, :integer, null: false
  column :status, :string, null: false
  column :placed_at, :datetime, null: false

  belongs_to :customer
  has_many :line_items

  def self.recent_danish_books
    joins(:customer, line_items: :product)
      .where(status: "paid", placed_at: about(90).days.ago..)
      .where(customers: { country: "DK" })
      .where(products: { category: "Books" })
      .distinct
      .order(placed_at: :desc)
      .limit(10)
  end
end
```

`left_joins` (`left_outer_joins`), `where.associated`, `where.missing`, `excluding`, `pick`,
`exists?` and `find_each` work on models too. Bare column names in `where`, `exclude` and `order`
qualify with the model's table, so joins stay unambiguous. For a hot query built once, use
`Order.from.joins(...)...query` ([docs/queries.md](queries.md#model-queries)).
`select`, `select_map`, `count`, `get`, `group_and_count` and the aggregates answer plain values.

## Writing

```ruby
book = Book.create(title: "Botchan")     # raises ValidationFailed
book.update(sold: true)                  # writes the columns that changed
book.title = "Kokoro"; book.save
book.set(title: "Mon").try_save          # the record, or false when refused: see book.errors
Book.find_or_create(title: "Mon") { |b| b.sold = true }
Book.where(sold: true).update(sold: false)     # every row at once: no validation, no hooks
book.destroy                             # with hooks; delete goes without
```

A save checks each column (present, type, length) and always calls `validate` so every error
shows at once; `errors.full_messages` says what is wrong. Write `validate` rules nil-safe (e.g.
`if pages && pages < 1`). If `validate` adds its own error on a missing `null: false` column
(or on its `belongs_to` association), the generic `"is not present"` message is omitted.
Constraint errors of the database (`UniqueConstraintViolation`) pass through.

Built-in rules can be called inside `validate`, with Rails' wording (override with `message:`),
`allow_nil:` / `allow_blank:`, and plain Ruby for `on: :create` (`if new?`) or conditions:

```ruby
def validate
  validates_presence :username, :email
  validates_length :username, in: 3..20        # minimum:, maximum:, is:, in:/within:, too_short:, too_long:, wrong_length:
  validates_format :email, with: /\A[^@\s]+@[^@\s]+\z/  # or without:
  validates_inclusion :role, in: %w[member mod admin]   # Array or Range (in: / within:)
  validates_numericality :age, only_integer: true, greater_than_or_equal_to: 13, allow_nil: true
  validates_uniqueness :email, scope: :org_id, case_sensitive: false
  validates_confirmation :password, password_confirmation, value: password if new?
end
```

Pass `value:` when validating a non-column attribute (such as `attr_accessor :password`).
`validates_uniqueness` excludes the record's own row when updating (single or composite primary
key), and `validates_confirmation` skips when the confirmation is `nil` and records mismatches
on `:"#{column}_confirmation"`. Column rules (`null: false`, `limit:`) keep their own messages
and run before `validate`.

`try_save` answers `false` only when the record itself is refused, and validates once. Constraint errors,
`StaleObject` and another record's `ValidationFailed` from a hook still raise.

Hooks are methods to override: `before_validation`, `before_create`, `before_save`, `after_create`,
`after_update`, `after_save`, `before_destroy`, `after_destroy`. They run in the save's
transaction, so raising in one undoes the write.

`after_create_commit`, `after_update_commit`, `after_destroy_commit`, then `after_commit`, run once the
outermost transaction commits, and never after a rollback. Use them to notify others: the row is already
written, so raising in one reaches the caller but undoes nothing. `previous(:stock)` is a column's value
before the last save, or its value now when that save didn't change it:

```ruby
def after_update_commit
  Restock.notify(self) if previous(:stock).zero? && stock.positive?
end
```

`has_many` / `has_one` (`one_to_many` / `one_to_one`) accept `dependent: :destroy` (other values
and `belongs_to` raise `ArgumentError`). On `destroy`, `before_destroy` runs first, then dependent
children are destroyed one by one with their own hooks in the same transaction (cycle-safe), then
the parent row is deleted, then `after_destroy` and commit hooks run. `delete` skips hooks and
leaves children alone.

`primary_key :code` names another key column, `primary_key :list_id, :word_id` a composite one:
`ListItem[list_id, word_id]`.

Use `:date` for a calendar date. The accessor returns a Ruby `Date`, and SQLite
stores its ISO 8601 calendar date. Declare the matching migration field with
`table.date :field`.

For a raw dataset that stores opaque bytes, use `Spinoff.blob(bytes)` as the
bound value. SQLite BLOB columns read as binary strings. Plain strings bind as
TEXT even if they were read from a binary input stream.

## Generating declarations and checking drift (CRuby only)

`require "spinoff/model_emitter"` (development/tooling only; never required by an app)
emits literal `table`, `primary_key`, `timestamps` and `column` macros from an existing
SQLite schema and checks model files or loaded models read-only:

```ruby
require "spinoff/model_emitter"

Spinoff::ModelEmitter.emit(
  db_or_path: "app.sqlite3", table: :books, class_name: "Book",
  path: "app/models/book.rb", superclass: "Record", dry_run: true
)

result = Spinoff::ModelEmitter.check_files(["app/models/book.rb"], db_or_path: "app.sqlite3")
abort result.problems.join("\n") unless result.ok?
```

`emit` replaces only the `# spinoff:schema:start` .. `# spinoff:schema:end` block,
preserving custom validations, associations and hooks. `check_files` and `check_models`
open the database read-only and never create or migrate it.
