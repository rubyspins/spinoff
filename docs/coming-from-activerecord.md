# Coming from ActiveRecord

Spinoff keeps ActiveRecord 8's everyday query shape in plain Ruby so Spinel compiles it to a
native binary without `method_missing`, `Arel`, or runtime metaprogramming.

| ActiveRecord 8 | Spinoff (`require "spinoff/model"`) |
| --- | --- |
| `belongs_to :customer`, `has_many :line_items`, `has_one :profile` | Same (`class_name:` and `foreign_key:` inferred from name; `has_many`/`has_one` accept `dependent: :destroy`; Sequel names `many_to_one` / `one_to_many` / `one_to_one` also work) |
| Schema inferred at boot | Declare `table :orders` and `column :name, :type` explicitly; check drift with `Spinoff::Model.problems` |
| `Order.joins(:customer, line_items: :product)` | Same (selects `"orders".*` and qualifies bare model columns automatically) |
| `Order.left_joins(:line_items)` / `left_outer_joins` | Same |
| `Order.where(status: "paid", placed_at: 90.days.ago..)` | `Order.where(status: "paid", placed_at: about(90).days.ago..)` composed with [`spin-span`](https://github.com/rubyspins/spin-span) (`include SpinSpan` or `SpinSpan[90].days.ago`, no monkey patches) |
| `Order.where(customers: { country: "DK" })` | Same |
| `Order.where.not(...)`, `where.associated(:line_items)`, `where.missing(:line_items)` | Same |
| `Order.distinct.order(placed_at: :desc).limit(10)` | Same (call `.all` or `.to_a` to run; a second `order` **replaces** the first rather than appending like Rails) |
| `Order.find(id)`, `find_by`, `find_by!`, `sole`, `find_sole_by`, `exists?(id_or_cond)` | Same (raises `Spinoff::NoExistingObject` / `Spinoff::SoleRecordExceeded`; `find` takes one primary key, use `where(id: ids).all` for many) |
| `pluck(:a, :b)`, `pick(:a)`, `ids`, `excluding(record)`, `reorder`, `offset`, `group`, `having` | Same |
| `includes(:customer)`, `preload(:customer)` | Same (aliases of `eager`) |
| `find_each(batch_size: 1000)` | Same (keyset-paged by primary key, never `OFFSET`) |
| kaminari, pagy, will_paginate: `Order.page(2).per(25)` | `Order.order(:id).page(2, per: 25)`, and `after(record)` for long lists. See [Lists in pages](queries.md#lists-in-pages) |
| `scope :paid, -> { where(status: "paid") }` | Class method: `def self.paid = where(status: "paid")` |
| Prebuilt reusable query (hot paths) | `Order.from.joins(...)...where(placed_at: Spinoff::ARG..).query` ([docs/queries.md](queries.md#model-queries)) |
| `after_create_commit :notify`, and the update, destroy and plain `after_commit` ones | Methods of the same names to override, run once the outermost transaction commits |
| `stock_previously_was` | `previous(:stock)` |
| `validates :title, presence: true, length: { in: 3..100 }, uniqueness: { scope: :org_id, case_sensitive: false }` | Call `validates_presence`, `validates_length`, `validates_format`, `validates_inclusion`, `validates_numericality`, `validates_uniqueness`, and `validates_confirmation` inside `def validate` (`on: :create` is `if new?`, `if:` is plain Ruby, non-columns take `value:`) |
| `t.string "username", collation: "NOCASE"` | `t.string :username, collate: "NOCASE"` ([docs/migrations.md](migrations.md#text-that-ignores-case)) |
| `if order.save … else render` | `if order.try_save` (`save` raises, as `save!` does) |
| `if order.update(params) … else render` | `if order.set(params).try_save` (`update` raises, as `update!` does) |

Differences that raise `ArgumentError` instead of answering silently:

- **Two associations to the same table or self-joins** (`joins(:sender, :recipient)`, `joins(:parent)`,
  `where.missing(:parent)`, `where.associated(:parent)`): table aliases are not automatic yet; use
  `rows.join(..., table_alias: ...)`. Joining the same association twice is idempotent, and `left_joins`
  followed by `joins` on the same association upgrades to an inner join.
- **Model records in `where` / `exclude`** (`where(sender_id: user)`): pass the primary key (`user.id`).
- **`where(nil)`**: only `where` with no arguments starts a `WhereChain`.
- **Multi-ID `find`** (`find([1, 2])`, `find(1, 2)` on a single-key model): use `where(id: [1, 2]).all`.
- **`limit` / `offset` on `update` or `delete`**: select the primary keys first (`where(id: select_map(:id)).delete`).

Left out on purpose: `Arel`, dynamic `find_by_*` methods, `ActiveSupport` monkey patches on
core classes (use `spin-span`'s `about(90).days.ago` instead of `90.days.ago`), STI, polymorphic
associations, `default_scope`, and nested attributes.
