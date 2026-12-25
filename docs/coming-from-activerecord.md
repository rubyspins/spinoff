# Coming from ActiveRecord

Spinoff keeps ActiveRecord 8's everyday query shape in plain Ruby so Spinel compiles it to a
native binary without `method_missing`, `Arel`, or runtime metaprogramming.

| ActiveRecord 8 | Spinoff (`require "spinoff/model"`) |
| --- | --- |
| `belongs_to :customer`, `has_many :line_items`, `has_one :profile` | Same (`class_name:` and `foreign_key:` inferred from name; Sequel names `many_to_one` / `one_to_many` / `one_to_one` also work) |
| Schema inferred at boot | Declare `table :orders` and `column :name, :type` explicitly; check drift with `Spinoff::Model.problems` |
| `Order.joins(:customer, line_items: :product)` | Same (selects `"orders".*` and qualifies bare model columns automatically) |
| `Order.left_joins(:line_items)` / `left_outer_joins` | Same |
| `Order.where(status: "paid", placed_at: 90.days.ago..)` | `Order.where(status: "paid", placed_at: about(90).days.ago..)` composed with [`spin-span`](https://github.com/rubyspins/spin-span) (`include SpinSpan` or `SpinSpan[90].days.ago`, no monkey patches) |
| `Order.where(customers: { country: "DK" })` | Same |
| `Order.where.not(...)`, `where.associated(:line_items)`, `where.missing(:line_items)` | Same |
| `Order.distinct.order(placed_at: :desc).limit(10)` | Same (call `.all` or `.to_a` to run) |
| `Order.find(id)`, `find_by`, `find_by!`, `sole`, `find_sole_by`, `exists?` | Same (raises `Spinoff::NoExistingObject` / `Spinoff::SoleRecordExceeded`) |
| `pluck(:a, :b)`, `pick(:a)`, `ids`, `excluding(record)`, `reorder`, `offset`, `group`, `having` | Same |
| `includes(:customer)`, `preload(:customer)` | Same (aliases of `eager`) |
| `find_each(batch_size: 1000)` | Same (keyset-paged by primary key, never `OFFSET`) |
| `scope :paid, -> { where(status: "paid") }` | Class method: `def self.paid = where(status: "paid")` |
| Prebuilt reusable query (hot paths) | `Order.from.joins(...)...where(placed_at: Spinoff::ARG..).query` ([docs/queries.md](queries.md#model-queries)) |
| `after_create_commit :notify`, and the update, destroy and plain `after_commit` ones | Methods of the same names to override, run once the outermost transaction commits |

Left out on purpose: `Arel`, dynamic `find_by_*` methods, `ActiveSupport` monkey patches on
core classes (use `spin-span`'s `about(90).days.ago` instead of `90.days.ago`), STI, polymorphic
associations, `default_scope`, and nested attributes.
