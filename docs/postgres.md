# PostgreSQL

`require "spinoff/postgres"` and connect with `Spinoff.postgres("postgres://localhost/app")`.
Datasets, migrations and models work as on SQLite; [contract.md](contract.md) lists what differs.
This page is what PostgreSQL adds.

## Columns

```ruby
db.create_table(:items) do |t|
  t.uuid :id, primary_key: true, default: Spinoff.lit("gen_random_uuid()")
  t.array :tags, :text, null: false, default: []
  t.jsonb :data, null: false, default: {}
  t.timestamptz :sold_at
  t.column :mood, Spinoff.lit("mood")      # an enum, or any other type
  t.index :tags, using: :gin
end
```

## Arrays and JSON

An Array is saved as an array and a Hash as JSON. For a JSON array, use `Spinoff.json(["new"])`. A
row holds both as text, as it does times:

```ruby
items.insert(tags: ["new", "red"], data: {kind: "pen", size: {cm: 14}})

row = items.first
Spinoff.array(row["tags"])               # ["new", "red"]; Spinoff.array(text, :integer) for numbers
JSON.parse(row["data"])

items.where(Spinoff.contains(:tags, ["new"]))             # @>, which a gin index serves
items.where(Spinoff.contains(:data, {kind: "pen"}))
items.where(Spinoff.json_at(:data, :size, :cm) => "14")   # ->>, always text
```

A model names them `:text_array`, `:integer_array` and `:json`, and converts both ways.

In `where`, a Hash value names a table's columns, so compare a whole document with
`where(data: Spinoff.json({kind: "pen"}))`.

## Row locks

```ruby
db.transaction do
  job = db[:jobs].where(done: false).order(:id).for_update.skip_locked.first
  db[:jobs].where(id: job["id"]).update(done: true) if job
end
```

`for_share` lets others read the rows but not change them. `nowait` raises `DatabaseBusy` instead
of waiting. SQLite has no row locks and ignores these: use `transaction(immediate: true)`.

When there is no row to lock yet, take a lock by name. It is held until the transaction ends:

```ruby
db.transaction(immediate: true) do
  db.advisory_lock("signup")
  db[:users].insert(email: email) unless db[:users].where(email: email).any?
end
```

SQLite has none and does nothing here, as `immediate: true` lets one writer in at a time, so the
same code runs on both.

## Other schemas

```ruby
users = Spinoff.qualify(:auth, :users)
db[users].where(id: 1).first
db[:posts].join(users, id: :user_id)
```

## Notifications

```ruby
db.notify(:jobs, "42")                                    # sent when the transaction commits

listener = Spinoff.postgres(url)                          # it does nothing else meanwhile
listener.listen(:jobs, loop: true) { |channel, pid, payload| run(payload) }
```

Without `loop:`, `listen` returns after one notification, or `nil` after `timeout:` seconds. A
`loop:` that responds to `call` is called after each notification and timeout, and ends the wait
by returning `:stop`. A notification sent while nobody listens is lost, so keep the work in a
table and read it when you start. A dropped connection raises `ConnectionLost`: listen again.

## Moving an app from SQLite

- **Writers:** SQLite lets one in at a time, so code there may look and then write. PostgreSQL
  lets many in: use a unique index with `insert_conflict`, `for_update`, or `advisory_lock` at the start of
  the transaction.
- **Rows inserted with their ids**, by a seed or an import, are not seen by the sequence. Call
  `db.reset_primary_key_sequence(:users)` afterwards, or the next insert repeats an id.
- **Times** come back without trailing zeros, `2026-01-01 00:00:00`: parse them with `Spinoff.time`,
  don't compare the text.
- **Raw SQL** has to run on both, or be written twice. Most of it has a method: `LIST` for a list
  of values, `ilike` with `escape_like` for `instr`, `function(:max, a, b)` for `greatest`,
  `function(:count).filter(...)` for a conditional count. `db.database_type` tells which one it is.
- **Triggers, full-text search and `PRAGMA`** are the database's own.
