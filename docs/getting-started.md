# Getting Started

Spinoff is not a fork or port of Sequel and shares no code with it. Sequel builds its
SQL generator, query DSL, adapters and models with metaprogramming (string
`class_eval`, `method_missing`, runtime `extend`, `define_method`) that Spinel refuses
by design. Spinoff keeps the shape of Sequel's dataset API and writes it in plain Ruby,
so the same code runs on CRuby and as a native binary.

Add the gem (`gem "spin-off"`; `Bundler.require` then loads it) and
`require "spinoff"`. A Spinel build finds it through
`spinel -I <the gem's lib>` (Spin Road's `road-build` adds that for you), or with
`require_relative` to a checkout.

```ruby
# Gemfile: gem "spin-off"
require "spinoff"   # or require_relative "spinoff/lib/spinoff" in a Spinel build

DB = Spinoff.sqlite("app.sqlite3")
DB.create_table(:items) do |t|
  t.primary_key :id
  t.text :name
  t.integer :price
  t.text :status
end
items = DB[:items]

id = items.insert(name: "Pen", price: 120, status: "active")
items.where(id: id).first          # {"id" => 1, "name" => "Pen", "price" => 120, "status" => "active"}

items.where(status: "active")
     .exclude(price: nil)
     .order(:name, Spinoff.desc(:price))
     .limit(10)
     .all

items.where(id: [1, 2, 3]).select(:id, :name).all   # IN
items.where((Spinoff[:price] > 100) & (Spinoff[:price] < 500)).count
items.where("name GLOB ?", "P*").count   # raw SQL, for what datasets have no method for
items.where(id: 2).get(:name)
items.where(status: "gone").update(status: "archived")   # rows changed
items.where(Spinoff[:price] < 100).update(price: Spinoff[:price] + 10)   # columns as values
items.where(status: Spinoff[:name]).count   # two columns compared
items.where(id: 2).delete
items.where(name: "O'Neil").sql    # SELECT * FROM "items" WHERE ("name" = 'O''Neil')

DB.transaction do                  # COMMIT, or ROLLBACK when the block raises
  items.insert(name: "Pad")
end
```

`require "spinoff/sql"` adds `SQL`, a shorter name for `Spinoff` in expressions:

```ruby
items.where((SQL[:price] > 100) & {status: "active"}).order(SQL.desc(:price)).all
```

Inside a class or module with an `SQL` constant of its own, that one wins: write `Spinoff` there.

## Joins

`join(:owners, item_id: :id)` is `INNER JOIN owners ON owners.item_id = items.id`: each key is
a column of the joined table, each value a column of the table before it, or of another,
`{items: :id}`. A number, `true` or `false` is a value: `join(:seats, room_id: :id, seat: 0)`. A
String would be a column, so text is an expression, `kind: Spinoff.lit("?", "Item")`. `left_join`
is the same, and `table_alias:` names the joined table (the conditions then need braces).

Once tables are joined, a Hash names whose column it is, in `where`, `exclude`, `select`,
`order`, `reverse_order`, `group` and the column readers:

```ruby
items.join(:users, {id: :owner_id}, table_alias: :owner)
     .where(owner: {role: 0})
     .order(owner: :name, items: :id)
     .select(items: :*, owner: {name: :owner_name})   # :*, a column, [columns] or {column => name}
     .all
```

## Selected values

`as` names a subquery's one value, or an expression, as a column. Both may hold values, bound like
any other:

```ruby
sold = Spinoff.from(:sales).where(item_id: Spinoff.qualify(:items, :id), status: "paid")
              .select(Spinoff.function(:count))
size = Spinoff.case({(Spinoff[:price] > 500) => "big"}, "small")
items.select(:id, sold.as(:sold), size.as(:size)).all
```

`empty?` and `any?` ask for one row. A query that runs often can be built once: see
[queries.md](queries.md).
