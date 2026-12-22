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
Book[1]                                  # or nil; with_pk! raises NoExistingObject
Book.first(title: "Botchan")
Book.where(sold: true).order(:title).limit(20).all
Book.order(:id).eager(:author, :reviews).all   # one query per association
Book.where(sold: true).select(:id)       # a plain Dataset of rows, as for where(id: ...)
book.author, book.reviews, book.reviews_dataset.count
```

`select`, `select_map`, `count`, `get`, `group_and_count` and the aggregates answer plain values.
For joins use `Book.rows`, the table's Dataset.

## Writing

```ruby
book = Book.create(title: "Botchan")     # raises ValidationFailed
book.update(sold: true)                  # writes the columns that changed
book.title = "Kokoro"; book.save
Book.find_or_create(title: "Mon") { |b| b.sold = true }
Book.where(sold: true).update(sold: false)     # every row at once: no validation, no hooks
book.destroy                             # with hooks; delete goes without
```

A save checks each column (present, type, length), then calls `validate`; `errors.full_messages`
says what is wrong. Constraint errors of the database (`UniqueConstraintViolation`) pass through.

Hooks are methods to override: `before_validation`, `before_create`, `before_save`, `after_create`,
`after_update`, `after_save`, `before_destroy`, `after_destroy`. They run in the save's
transaction, so raising in one undoes the write.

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
