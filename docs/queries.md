# Reusable queries

A dataset copies itself and writes its SQL again on every `where`, and it holds one
connection. For a query that runs often, build it once, with `Spinoff::ARG` for each value it
is given later:

```ruby
MEMBER = Spinoff.from(:memberships).where(room_id: Spinoff::ARG, user_id: Spinoff::ARG).query

MEMBER.any?(db, room_id, user_id)
```

`Spinoff.from(:table)` is a dataset on no connection; `db[:table]...query` works too. The
query keeps its SQL text, takes the connection first and then one value for each `ARG`, in
the order of the placeholders in the SQL (`SELECT`, `JOIN`, `WHERE`, `ORDER BY`). It can be a constant
shared by threads that each hold their own connection, and each connection prepares it once.

| Method | Returns |
| --- | --- |
| `all(db, *values)`, `each(db, *values) { \|row\| }` | rows as Hashes |
| `first(db, *values)` | the first row, or `nil` |
| `get(db, *values)` | the first column of the first row, or `nil` |
| `select_map(db, *values)`, `select_rows(db, *values)` | the first column, or every row as an Array |
| `count`, `any?`, `empty?` | as on a dataset |

`ARG` stands where a value is bound: in a `where` Hash, a range (`Spinoff::ARG..`,
`..Spinoff::ARG`, `Spinoff::ARG..Spinoff::ARG`), a `where` or `Spinoff.lit` fragment, an
expression, an array. `limit` and `offset` are part of the SQL, so they take Integers. A
query's `where(name: Spinoff::ARG)` is `name = ?`, so giving it `nil` matches nothing: ask
for `IS NULL` with `where(name: nil)`.

`LIST` takes an Array of any length, bound as one value, so the SQL stays the same:

```ruby
NAMED = Spinoff.from(:users).where(id: Spinoff::LIST).query

NAMED.all(db, [1, 2, 3])
```

It holds numbers, text, times, booleans and `nil`, and an empty one matches nothing. SQLite
reads it with `json_each`, PostgreSQL as an array.

## Model queries

`Model.from` starts a detached `ModelDataset` with no connection. Ending it with `.query` builds
a `Spinoff::ModelQuery` whose SQL is written once and hydrates records directly in one pass:

```ruby
RECENT = Order.from
  .joins(:customer, line_items: :product)
  .where(status: "paid", placed_at: Spinoff::ARG..)
  .where(customers: { country: "DK" })
  .where(products: { category: "Books" })
  .distinct
  .order(placed_at: :desc)
  .limit(10)
  .query

RECENT.all(db, SpinSpan[90].days.ago)    # Array of Order records (using spin-span, or any Time)
RECENT.first(db, SpinSpan[90].days.ago)  # first Order or nil
```

`each`, `count`, `any?`, `empty?` and `includes`/`eager` work on `ModelQuery` too.

## Answers as JSON

`json_query(root)` in place of `query` gives the answer as JSON text the database writes, under
that key. No Ruby object is made for a row, which suits an API that sends rows as they are:

```ruby
require "spinoff/sql" # SQL is a shorter name for Spinoff

POSTS = SQL.from(:posts).select(:id, :body).order(SQL.desc(:id)).limit(20).json_query("posts")
POST = SQL.from(:posts).where(id: SQL::ARG).select(:id, :body).json_query("post")

POSTS.all(db)         # {"posts":[{"id":2,"body":"Hi"},{"id":1,"body":"Hello"}]}
POST.first(db, id)    # {"post":{"id":2,"body":"Hi"}}, or nil
```

Keys are the selected columns in order, so `select` them by name and give an expression one with
`as`. Values are as the database stores them: SQLite's booleans are 1 and 0, its JSON columns are
strings, and a BLOB raises. PostgreSQL writes times with a `T`.

## Why it looks like this

Sequel's prepared statements name their arguments (`:$id`) and define a method for each at run
time. Spinel compiles no `define_method`, `method_missing` or computed `send`, and a positional
value needs no lookup by name, so a query is a plain object with plain methods. The connection
is an argument, not state, so one object serves every thread and no wrapper is made per call.
Writes have no query form: use a dataset, or `db.write(sql, binds)`.
