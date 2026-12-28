require "minitest/autorun"
require_relative "../lib/spinoff"

# Conditions, orders and selections beyond plain columns.
class DatasetFeaturesTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE words (id INTEGER PRIMARY KEY, term TEXT, kind TEXT, rank INTEGER);" \
            "CREATE TABLE notes (id INTEGER PRIMARY KEY, word_id INTEGER, term TEXT)")
    @words = @db[:words]
    [["pen", "n", 3], ["pencil", "n", 1], ["run", "v", 2], ["50%", "n", nil]].each { |t, k, r| @words.insert(term: t, kind: k, rank: r) }
    @db[:notes].insert(word_id: 1, term: "for ink")
  end

  def test_or_and_like
    assert_equal [1, 3], @words.where(Spinoff.or({ term: "pen" }, { kind: "v", rank: 2 })).select_map(:id)
    assert_equal [1, 2], @words.where(Spinoff.like(:term, "pen%")).order(:id).select_map(:id)
    assert_equal [4], @words.where(Spinoff.like(:term, "%#{Spinoff.escape_like("0%")}")).select_map(:id)
    assert_equal [3], @words.exclude(Spinoff.or(Spinoff.like(:term, "pen%"), { rank: nil })).select_map(:id)
    dotted = Spinoff.lit("replace(\"term\", ?, '')", "e")
    assert_equal [1, 2], @words.where(Spinoff.like(dotted, "pn%")).order(:id).select_map(:id)
    notes = @db[:notes].select(:word_id)
    assert_equal [1, 2], @words.where(Spinoff.or({ id: notes }, { rank: 0...2 })).where(kind: "n").order(:id).select_map(:id)
    assert_raises(ArgumentError) { Spinoff.or }
  end

  def test_where_compares_with_another_column_or_an_expression
    joined = @words.join(:notes, word_id: :id)
    assert_equal 0, joined.where(notes: { term: Spinoff.qualify(:words, :term) }).count
    @db[:notes].insert(word_id: 3, term: "run")
    assert_equal ["run"], joined.where(notes: { term: Spinoff.qualify(:words, :term) }).select_map(words: :term)
    assert_equal ["pen"], joined.exclude(notes: { term: Spinoff.qualify(:words, :term) }).select_map(words: :term)
    assert_equal [1], @words.where(id: Spinoff[:rank] - 2, kind: "n").select_map(:id)
    assert_equal ["run"], @words.where(term: Spinoff.lit("lower(?)", "RUN"), kind: "v").select_map(:term)
  end

  def test_a_subquery_is_a_selected_value
    notes = Spinoff.from(:notes).where(word_id: Spinoff.qualify(:words, :id)).select(Spinoff.function(:count)).as(:notes)
    assert_equal [["pen", 1], ["pencil", 0]], @words.where(id: [1, 2]).order(:id).select_rows(:term, notes)
    assert_equal "pen", @words.select(:term, notes).order(Spinoff.desc(:notes)).first["term"]
  end

  def test_a_selected_subquery_holds_values
    ink = Spinoff.from(:notes).where(word_id: Spinoff.qualify(:words, :id), term: "for ink").select(Spinoff.function(:count)).as(:ink)
    words = @words.where(kind: "n").order(Spinoff.lit("coalesce(\"rank\", ?)", 9)).select(:term, ink)
    assert_equal [["pencil", 0], ["pen", 1], ["50%", 0]], words.map { |row| row.values_at("term", "ink") }
    assert_equal [3, true, "pencil"], [words.count, words.any?, words.first["term"]]
    assert_includes words.sql, "\"term\" = 'for ink'"
    assert_equal [1, 0], @words.where(id: [1, 2]).order(:id).select_map(ink)
    assert_equal [["pen"]], words.select(:term).where(id: 1).select_rows(:term)
  end

  def test_a_selected_expression_holds_values
    size = Spinoff.case({ { rank: 0...3 } => "low" }, "high").as(:size)
    assert_equal %w[high low low high], @words.order(:id).select_map(size)
    assert_equal "low", @words.where(id: 2).get(size)
    assert_equal({ "pen" => "high" }, @words.where(id: 1).select_hash(:term, size))
    both = @words.where(id: 1).select(Spinoff.lit("?", "word").as(:source), :term)
      .union(@db[:notes].where(word_id: 1).select(Spinoff.as(Spinoff.lit("?", "note"), :source), :term), all: true)
    assert_equal [["note", "for ink"], %w[word pen]], both.order(:source).select_rows(:source, :term)
    assert_equal [2], @db[:notes].with(:low, @words.where(rank: 1).select(:id, size)).join(:low, id: 2).select_map(low: :id)
  end

  def test_a_query_takes_the_values_of_its_columns_first
    named = Spinoff.from(:notes).where(word_id: Spinoff.qualify(:words, :id), term: Spinoff::ARG).select(Spinoff.function(:count)).as(:named)
    query = Spinoff.from(:words).join(:notes, word_id: :id, id: Spinoff::ARG).where(words: { kind: Spinoff::ARG })
      .select({ words: :term }, named).query
    assert_equal [{ "term" => "pen", "named" => 1 }], query.all(@db, "for ink", 1, "n")
    assert_equal [true, false, 0], [query.any?(@db, "x", 1, "n"), query.any?(@db, "x", 1, "v"), query.count(@db, "x", 2, "n")]
    plain = Spinoff.from(:words).join(:notes, word_id: :id, id: Spinoff::ARG).where(words: { kind: Spinoff::ARG }).query
    refute_includes plain.instance_variable_get(:@exists_sql), "_spinoff"
    assert_equal [true, false], [plain.any?(@db, 1, "n"), plain.any?(@db, 2, "n")]
  end

  def test_order_by_an_expression
    exact = Spinoff.lit("CASE WHEN \"term\" = ? THEN 0 ELSE 1 END", "run")
    scope = @words.where(Spinoff.or({ kind: "n" }, { kind: "v" })).order(exact, Spinoff.lit("coalesce(\"rank\", 9)"))
    assert_equal %w[run pencil pen 50%], scope.select_map(:term)
    assert_equal 4, scope.count
    assert_equal "run", scope.get(:term)
    assert_includes scope.limit(2).sql, "CASE WHEN \"term\" = 'run'"
    assert_equal [1, 2, 3, 4], scope.order(:id).select_map(:id)
    assert_equal [4, 3, 2, 1], scope.reverse_order(:id).select_map(:id)
  end

  def test_distinct_and_selections
    assert_equal %w[n v], @words.select(:kind).distinct.order(:kind).select_map(:kind)
    assert_equal 2, @words.select(:kind).distinct.count
    assert_equal [["pen", 3], ["pencil", 1]], @words.where(id: [1, 2]).order(:id).select_rows(:term, :rank)
    assert_equal({ "pen" => 1, "run" => 3 }, @words.where(id: [1, 3]).select_hash(:term, :id))
    assert_equal({ "n" => %w[pen pencil 50%], "v" => ["run"] }, @words.order(:id).select_hash_groups(:kind, :term))
  end

  def test_joined_columns_of_one_name_stay_apart
    joined = @words.join(:notes, word_id: :id)
    term = Spinoff.qualify(:words, :term)
    note = Spinoff.qualify(:notes, :term)
    assert_equal [["pen", "for ink"]], joined.select_rows(term, note)
    assert_equal ["for ink"], joined.select_map(note)
    assert_equal({ "pen" => "for ink" }, joined.select_hash(term, note))
  end

  def test_presence
    assert @words.any?
    assert @words.where(id: 9).none?
    assert @db.table_exists?(:words)
    refute @db.table_exists?("verbs")
    assert_equal [{ "1" => 1 }], @words.where(id: 1).select(Spinoff.lit("1")).all
    assert_raises(ArgumentError) { @words.group(Spinoff.lit("1")) }
  end
end
