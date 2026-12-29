require "minitest/autorun"
require_relative "../lib/spinoff"

class QueriesTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run(
      "CREATE TABLE items (" \
      "id INTEGER PRIMARY KEY AUTOINCREMENT, " \
      "name TEXT NOT NULL UNIQUE, " \
      "kind TEXT, " \
      "price INTEGER)"
    )
    @items = @db[:items]
  end

  def teardown = @db.close

  # --- #2: multi_insert and import ---

  def test_multi_insert_and_import_basic_empty_and_sparse
    assert_equal 0, @items.multi_insert([])
    assert_equal 0, @items.import(%i[name price], [])
    assert_equal [], @items.returning(:id).multi_insert([])
    assert_nil(@items.returning(:id).multi_insert([]) { |_r| flunk "should not yield" })

    n = @items.multi_insert([
                              { name: "Pen", kind: "write", price: 120 },
                              { name: "O'Neil \"q\"", price: nil },
                              { "name" => "Café ✓", "kind" => "write", "price" => 300 }
                            ])
    assert_equal 3, n
    assert_equal [
      { "name" => "Pen", "kind" => "write", "price" => 120 },
      { "name" => "O'Neil \"q\"", "kind" => nil, "price" => nil },
      { "name" => "Café ✓", "kind" => "write", "price" => 300 }
    ], @items.order(:id).select(:name, :kind, :price).all

    n2 = @items.import(%i[name kind price], [
                         ["Ink", "write", 450],
                         ["Pad", "paper", Spinoff.lit("? * 2", 50)]
                       ])
    assert_equal 2, n2
    assert_equal 100, @items.where(name: "Pad").get(:price)
  end

  def test_import_splits_at_bind_limit_inside_one_transaction
    # 600 rows * 3 columns = 1800 binds > SQLiteDialect#max_bind_variables (999)
    rows = (1..600).map { |i| ["item-#{i}", i.even? ? "even" : "odd", i * 10] }
    inserted = @items.import(%i[name kind price], rows)
    assert_equal 600, inserted
    assert_equal 600, @items.count
    assert_equal 6000, @items.where(name: "item-600").get(:price)

    # Atomicity across chunks: duplicate in chunk 2 rolls back chunk 1 too.
    bad_rows = (1..500).map { |i| ["tx-#{i}", "k", i] } + [["item-1", "dup", 0]]
    assert_raises(Spinoff::UniqueConstraintViolation) do
      @items.import(%i[name kind price], bad_rows, slice: 200)
    end
    assert_equal 600, @items.count
    assert_equal 0, @items.where(name: "tx-1").count
  end

  def test_multi_insert_and_import_with_conflict_and_returning
    @items.import(%i[name kind price], [["Pen", "w", 100], ["Ink", "w", 200]])

    # DO NOTHING skips Pen, inserts Nib
    ret = @items.insert_conflict.returning(:name, :price)
      .multi_insert([{ name: "Pen", kind: "w", price: 1 }, { name: "Nib", kind: "w", price: 50 }])
    assert_equal [{ "name" => "Nib", "price" => 50 }], ret

    # DO UPDATE returns updated and inserted rows across multiple slices
    streamed = []
    upsert = @items.insert_conflict(target: [:name], update: { price: Spinoff.excluded(:price) })
    res = upsert.returning(:name, :price).import(
      %i[name kind price],
      [["Pen", "w", 500], ["Cap", "w", 75], ["Ink", "w", 600]],
      slice: 2
    ) { |row| streamed << row }
    assert_nil res
    assert_equal [
      { "name" => "Pen", "price" => 500 },
      { "name" => "Cap", "price" => 75 },
      { "name" => "Ink", "price" => 600 }
    ], streamed

    assert_raises(ArgumentError) { @items.import([], [["a"]]) }
    assert_raises(ArgumentError) { @items.import(%i[name price], [["only-one"]]) }
    assert_raises(ArgumentError) { @items.import([:name], [["a"]], slice: 0) }
  end

  # --- #3: after_commit and after_rollback ---

  def test_after_commit_and_after_rollback_with_savepoints
    log = []
    @db.after_commit { log << :outside_commit }
    @db.after_rollback { log << :outside_rollback }
    assert_equal [:outside_commit], log

    log.clear
    @db.transaction do
      @items.insert(name: "A", price: 1)
      @db.after_commit { log << [:outer_commit, @db.in_transaction?] }
      @db.after_rollback { log << :outer_rollback }

      begin
        @db.transaction do
          @items.insert(name: "RolledBack", price: 2)
          @db.after_commit { log << :sp_bad_commit }
          @db.after_rollback { log << [:sp_bad_rollback, @db.in_transaction?] }
          raise ArgumentError, "undo savepoint"
        end
      rescue ArgumentError
        nil
      end

      @db.transaction do
        @items.insert(name: "Kept", price: 3)
        @db.after_commit { log << :sp_ok_commit }
        @db.after_rollback { log << :sp_ok_rollback }
      end
      assert_equal [[:sp_bad_rollback, true]], log
    end
    assert_equal [[:sp_bad_rollback, true], [:outer_commit, false], :sp_ok_commit], log
    assert_equal %w[A Kept], @items.order(:id).select_map(:name)
  end

  def test_after_rollback_runs_on_outer_rollback_and_promoted_savepoint_hooks
    log = []
    @db.transaction(rollback: true) do
      @db.after_commit { log << :outer_commit }
      @db.after_rollback { log << [:outer_rollback, @db.in_transaction?] }
      @db.transaction do
        @db.after_commit { log << :sp_commit }
        @db.after_rollback { log << :sp_rollback }
      end
      assert_equal [], log
    end
    assert_equal [[:outer_rollback, false], :sp_rollback], log

    # Exception rollback
    log.clear
    assert_raises(RuntimeError) do
      @db.transaction do
        @db.after_commit { log << :never }
        @db.after_rollback { log << :raised_rollback }
        raise "boom"
      end
    end
    assert_equal [:raised_rollback], log

    # break exit commits and runs after_commit
    log.clear
    val = @db.transaction do
      @db.after_commit { log << :break_commit }
      @db.after_rollback { log << :break_rollback }
      break :done
    end
    assert_equal :done, val
    assert_equal [:break_commit], log

    assert_raises(ArgumentError) { @db.after_commit }
    assert_raises(ArgumentError) { @db.after_rollback }
  end

  # --- #4: paged_each (keyset pagination) ---

  def test_paged_each_single_and_composite_orders_and_errors
    @items.import(%i[name kind price], [
                    ["a", "k1", 10],
                    ["b", "k1", 30],
                    ["c", "k2", 20],
                    ["d", "k1", 30],
                    ["e", "k2", 10]
                  ])

    # Single ASC key
    seen = []
    @items.order(:id).paged_each(rows_per_fetch: 2) { |r| seen << r["name"] }
    assert_equal %w[a b c d e], seen

    # Composite mixed DESC + ASC key (handles ties on price!)
    seen_comp = []
    @items.order(Spinoff.desc(:price), :id).paged_each(rows_per_fetch: 2) { |r| seen_comp << [r["price"], r["name"]] }
    assert_equal [[30, "b"], [30, "d"], [20, "c"], [10, "a"], [10, "e"]], seen_comp

    # Empty result
    empty_seen = []
    @items.where(kind: "none").order(:id).paged_each(rows_per_fetch: 2) { |r| empty_seen << r }
    assert_equal [], empty_seen

    # Early break
    first_two = []
    @items.order(:id).paged_each(rows_per_fetch: 2) do |r|
      first_two << r["name"]
      break if first_two.length == 2
    end
    assert_equal %w[a b], first_two

    # Validation errors
    assert_raises(ArgumentError) { @items.paged_each { |_r| } }
    assert_raises(ArgumentError) { @items.order(:id).limit(2).paged_each { |_r| } }
    assert_raises(ArgumentError) { @items.order(:id).offset(1).paged_each { |_r| } }
    assert_raises(ArgumentError) { @items.order(:id).paged_each(rows_per_fetch: 0) { |_r| } }
    assert_raises(ArgumentError) { @items.order(Spinoff.lit("length(\"name\")")).paged_each { |_r| } }
    assert_raises(ArgumentError) { @items.select(:name).order(:id).paged_each(rows_per_fetch: 2) { |_r| } }
    # An expression's value is not in the row, so it cannot be the next page's key.
    assert_raises(ArgumentError) { @items.order(Spinoff.function(:lower, :name)).paged_each(rows_per_fetch: 1) { |_r| } }
  end

  # --- page and after ---

  def names(rows) = rows.map { |row| row["name"] }

  def add_five_items = @items.import(%i[name kind price], [["a", "k1", 10], ["b", "k1", 30], ["c", "k2", 20], ["d", "k1", 30], ["e", "k2", 10]])

  def test_page_knows_its_neighbours_and_counts_only_when_asked
    add_five_items
    list = @items.order(:id)
    first = list.page(1, per: 2)
    assert_equal [1, %w[a b], nil, 2], [first.number, names(first.rows), first.previous_page, first.next_page]
    last = list.page(3, per: 2)
    assert_equal [%w[e], 2, nil], [names(last.rows), last.previous_page, last.next_page]
    assert_equal [5, 3], [last.total, last.last_page]
    full = list.where(kind: "k2").page(1, per: 2)
    assert_equal [%w[c e], nil, 2, 1], [names(full.rows), full.next_page, full.total, full.last_page]
    beyond = list.page(9, per: 2)
    assert_equal [true, 8, nil], [beyond.empty?, beyond.previous_page, beyond.next_page]
    none = list.where(kind: "none").page(1)
    assert_equal [true, 25, 0, 1], [none.empty?, none.per, none.total, none.last_page]
    assert_equal %w[b d], names(@items.order(Spinoff.lit("price * ?", -1), :id).page(1, per: 2).rows)
  end

  def test_page_refusals
    [0, -1, "2", nil, 1.5].each { |number| assert_raises(ArgumentError) { @items.order(:id).page(number) } }
    assert_raises(ArgumentError) { @items.order(:id).page(1, per: 0) }
    assert_raises(ArgumentError) { @items.page(1) }
    assert_raises(ArgumentError) { @items.order(:id).limit(3).page(1) }
    assert_raises(ArgumentError) { @items.order(:id).offset(3).page(1) }
  end

  def test_after_follows_the_order
    add_five_items
    assert_equal %w[c d], names(@items.order(:id).after(2).limit(2).all)
    assert_equal %w[b a], names(@items.reverse_order(:id).after(3).all)
    down = @items.order(Spinoff.desc(:price), Spinoff.desc(:id))
    assert_equal %w[b c e a], names(down.after(30, 4).all)
    mixed = @items.order(Spinoff.desc(:price), :id)
    assert_equal %w[d c a e], names(mixed.after(30, 2).all)
    assert_equal %w[a e], names(mixed.after(mixed.all[2]).all)
    assert_equal %w[d a], names(@items.where(Spinoff.or({ kind: "k1" }, { price: 0 })).order(Spinoff.desc(:price), :id).after(30, 2).all)
    assert_equal %w[c d e], names(@items.order(:id).limit(3).after(2).all)
  end

  def test_after_reads_an_index_from_its_place
    @db.run("CREATE INDEX items_price_id ON items (price, id); CREATE INDEX items_mixed ON items (price DESC, id)")
    [@items.order(:price, :id), @items.order(Spinoff.desc(:price), :id)].each do |list|
      plan = @db.fetch_all("EXPLAIN QUERY PLAN #{list.select(:id).after(10, 1).sql}").map { |row| row["detail"] }.join(" ")
      assert_match(/\ASEARCH items USING .*price/, plan)
      refute_match(/TEMP B-TREE/, plan)
    end
  end

  def test_after_in_a_reusable_query
    add_five_items
    query = Spinoff.from(:items).order(:price, :id).after(Spinoff::ARG, Spinoff::ARG).limit(2).query
    assert_equal %w[c b], names(query.all(@db, 10, 5))
    assert_raises(ArgumentError) { @items.order(Spinoff.desc(:price), :id).after(Spinoff::ARG, Spinoff::ARG) }
  end

  def test_after_refusals
    list = @items.order(:price, :id)
    assert_raises(ArgumentError) { @items.after(1) }
    assert_raises(ArgumentError) { list.after }
    assert_raises(ArgumentError) { list.after(1) }
    assert_raises(ArgumentError) { list.after(nil, 1) }
    assert_raises(ArgumentError) { list.after({ "id" => 1 }) }
    assert_raises(ArgumentError) { list.offset(2).after(1, 1) }
    assert_raises(ArgumentError) { @items.order(Spinoff.function(:lower, :name)).after("a") }
  end

  def test_join_on_a_union
    all = @items.union(@items)
    assert_equal all.count, all.join(:items, id: :id).count
  end

  # --- #6: union, exists, avg, last ---

  def test_union_exists_avg_and_last
    @items.import(%i[name kind price], [
                    ["Pen", "write", 100],
                    ["Ink", "write", 300],
                    ["Pad", "paper", 200],
                    ["Box", "store", nil]
                  ])

    # avg
    assert_in_delta 200.0, @items.avg(:price), 1e-9
    assert_nil @items.where(kind: "missing").avg(:price)

    # last and last(n)
    assert_equal "Box", @items.order(:id).last["name"]
    assert_equal %w[Box Pad], @items.order(:id).last(2).map { |r| r["name"] }
    assert_equal "Pen", @items.reverse_order(:id).last["name"]
    assert_nil @items.where(kind: "none").order(:id).last
    assert_raises(ArgumentError) { @items.last }

    # exists
    @db.run("CREATE TABLE tags (id INTEGER PRIMARY KEY, item_id INTEGER, label TEXT)")
    @db[:tags].import(%i[item_id label], [[1, "sale"], [2, "new"]])
    tagged = @db[:tags].where("\"tags\".\"item_id\" = \"items\".\"id\"").where(label: "sale")
    assert_equal ["Pen"], @items.where(tagged.exists).select_map(:name)
    assert_equal %w[Ink Pad Box], @items.exclude(tagged.exists).order(:id).select_map(:name)

    # union and union(all: true), including branches with order/limit and post-union chaining
    u1 = @items.where(kind: "write").select(:name, :price)
    u2 = @items.where(price: 100..200).select(:name, :price)
    assert_equal %w[Ink Pad Pen], u1.union(u2).order(:name).select_map(:name)
    assert_equal %w[Ink Pad Pen Pen], u1.union(u2, all: true).order(:name).select_map(:name)
    assert_equal 3, u1.union(u2).count
    assert_equal ["Pad"], u1.union(u2).where(price: 200).select_map(:name)

    # Branch with its own order & limit
    top_write = @items.where(kind: "write").order(Spinoff.desc(:price)).limit(1).select(:name)
    top_paper = @items.where(kind: "paper").order(:id).limit(1).select(:name)
    assert_equal %w[Ink Pad], top_write.union(top_paper).order(:name).select_map(:name)

    assert_raises(ArgumentError) { u1.union(u2).delete }
  end

  # --- #7: with (CTE), with_recursive, and window functions (over) ---

  def test_with_cte_with_recursive_and_window_over
    @items.import(%i[name kind price], [
                    ["Pen", "write", 100],
                    ["Ink", "write", 300],
                    ["Nib", "write", 200],
                    ["Pad", "paper", 150],
                    ["Card", "paper", 50]
                  ])

    # Non-recursive CTE with bound values in both CTE and outer query
    expensive = @items.where("price >= ?", 150).select(:name, :kind, :price)
    cte_rows = @db[:expensive].with(:expensive, expensive).where(kind: "write").order(:price).all
    assert_equal [
      { "name" => "Nib", "kind" => "write", "price" => 200 },
      { "name" => "Ink", "kind" => "write", "price" => 300 }
    ], cte_rows

    # Recursive CTE for a category tree
    @db.run("CREATE TABLE nodes (id INTEGER PRIMARY KEY, parent_id INTEGER, name TEXT NOT NULL)")
    @db[:nodes].import(%i[id parent_id name], [
                         [1, nil, "root"],
                         [2, 1, "child-a"],
                         [3, 1, "child-b"],
                         [4, 2, "leaf-a1"],
                         [5, nil, "other-root"]
                       ])
    base = @db[:nodes].where(id: 1).select(:id, :name)
    step = @db[:nodes].join(:tree, id: :parent_id).select(Spinoff.qualify(:nodes, :id), Spinoff.qualify(:nodes, :name))
    tree = @db[:tree].with_recursive(:tree, base, step, args: %i[id name]).order(:id).select_map(:name)
    assert_equal %w[root child-a child-b leaf-a1], tree

    # Window functions: row_number() OVER (PARTITION BY ... ORDER BY ...) and running sum
    rn = Spinoff.function(:row_number).over(partition: :kind, order: [Spinoff.desc(:price), :id]).as(:rn)
    running = Spinoff.over(Spinoff.function(:sum, :price), partition: :kind, order: :id, frame: :rows).as(:running)
    win = @items.select(:name, :kind, :price, rn, running).order(:kind, :rn).all
    assert_equal [
      { "name" => "Pad", "kind" => "paper", "price" => 150, "rn" => 1, "running" => 150 },
      { "name" => "Card", "kind" => "paper", "price" => 50, "rn" => 2, "running" => 200 },
      { "name" => "Ink", "kind" => "write", "price" => 300, "rn" => 1, "running" => 400 },
      { "name" => "Nib", "kind" => "write", "price" => 200, "rn" => 2, "running" => 600 },
      { "name" => "Pen", "kind" => "write", "price" => 100, "rn" => 3, "running" => 100 }
    ], win
  end

  # --- Expressions ---

  def expression_items = @items.import(%i[name kind price], [["Pen", "write", 100], ["Pad", "paper", 200], ["Nib", nil, nil]])

  def test_expressions_update_a_column_from_itself
    expression_items
    assert_equal 1, @items.where(name: "Pen").update(price: (Spinoff[:price] + 10) * 2 - 20)
    assert_equal 1, @items.where(name: "Pad").update(price: Spinoff[:price] / 3 + :id)
    assert_equal [200, 68, nil], @items.order(:id).select_map(:price)
  end

  def test_expressions_as_conditions
    expression_items
    price = Spinoff[:price]
    names = ->(condition) { @items.where(condition).order(:id).select_map(:name) }
    assert_equal %w[Pad], names.call(price > 100)
    assert_equal %w[Pen Pad], names.call(price >= 100)
    assert_equal %w[Pen], names.call(price < 200)
    assert_equal %w[Pen Pad], names.call(price <= 200)
    assert_equal %w[Pad], names.call((price >= 100) & { kind: "paper" })
    assert_equal %w[Pen Nib], names.call((price < 200) | { kind: nil })
    assert_equal %w[Pad], names.call((price > 0) & Spinoff.lit("name = ? OR name = ?", "Pad", "Ink"))
    assert_equal %w[Nib], names.call((price > 0) & { kind: "none" } | Spinoff.like(:name, "Ni%"))
    assert_equal %w[Pen], @items.exclude(price > 100).select_map(:name)
    assert_equal %w[Pen Pad], @items.where(price > :id).order(Spinoff[:price] * -1).select_map(:name).reverse
  end

  def test_cast
    assert_equal %(CAST("price" AS text)), Spinoff.cast(:price, :text).sql
    @items.insert(name: "Pen", price: 120)
    assert_equal "120", @items.get(Spinoff.cast(:price, :text))
    assert_equal({ "price" => "120" }, @items.select(Spinoff.cast(:price, :text).as(:price)).first)
    assert @items.where(Spinoff.cast("7", :integer) > 6).any?
    assert_equal "CAST(? AS numeric(10, 2))", Spinoff.cast(1, "numeric(10, 2)").sql
    ["", "text) --", "int; DROP"].each { |type| assert_raises(ArgumentError) { Spinoff.cast(:price, type) } }
  end

  def test_case_takes_the_first_condition_that_holds
    expression_items
    @items.update(price: Spinoff.case({ { kind: nil } => 1, (Spinoff[:price] > 150) => :id, { name: "Pad" } => 9 }, 0))
    assert_equal [0, 2, 1], @items.order(:id).select_map(:price)
    @items.update(kind: Spinoff.case({ (Spinoff[:price] > 0) => "some" }, nil))
    assert_equal [nil, "some", "some"], @items.order(:id).select_map(:kind)
    assert_raises(ArgumentError) { Spinoff.case({}, 1) }
  end

  def test_functions_of_values
    expression_items
    @items.where(name: "Pen").update(price: Spinoff.function(:max, Spinoff[:price] - 500, 0))
    @items.where(name: "Nib").update(price: Spinoff.function(:coalesce, :price, 7), kind: Spinoff.function(:coalesce, "kind", Spinoff.lit("?", "x")))
    assert_equal [[0, "write"], [200, "paper"], [7, "x"]], @items.order(:id).select_rows(:price, :kind)
    assert_equal %w[Nib Pad Pen], @items.order(Spinoff.function(:lower, :name)).select_map(:name)
    assert_equal 3, @items.get(Spinoff.function(:count))
  end

  def test_expressions_in_upserts_and_unchanged_operands
    expression_items
    price = Spinoff[Spinoff.qualify(:items, :price)]
    refute_same price, price + 1
    upsert = @items.insert_conflict(target: [:name], update: { price: price + Spinoff.excluded(:price) })
    assert_equal [{ "price" => 105 }], upsert.returning(:price).insert(name: "Pen", price: 5)
    assert_empty price.binds
    assert_equal "\"items\".\"price\"", price.sql
  end
end
