require "minitest/autorun"
require_relative "../lib/spinoff"

class AggregateTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE log (user_id INTEGER, term TEXT, day TEXT, at INTEGER)")
    @log = @db[:log]
    [[1, "plie", "2026-12-01", 10], [1, "plie", "2026-12-02", 30], [1, "tendu", "2026-12-02", 20],
     [2, "plie", "2026-12-03", 5]].each do |user, term, day, at|
      @log.insert(user_id: user, term:, day:, at:)
    end
  end

  def test_max_min_sum
    assert_equal 30, @log.max(:at)
    assert_equal 5, @log.min(:at)
    assert_equal 65, @log.sum(:at)
    assert_equal 20, @log.where(user_id: 1, term: "tendu").max(:at)
    assert_nil @log.where(user_id: 9).max(:at)
  end

  def test_group_and_count
    rows = @log.where(user_id: 1).group_and_count(:day).order(:day).all
    assert_equal [{ "day" => "2026-12-01", "count" => 1 }, { "day" => "2026-12-02", "count" => 2 }], rows
  end

  # gamification's "terms first reviewed since": group, aggregate, having.
  def test_group_select_function_and_having
    first_at = Spinoff.function(:min, :at)
    rows = @log.where(user_id: 1).group(:term).select(:term, Spinoff.as(first_at, :first_at))
      .having("min(\"at\") >= ?", 15).all
    assert_equal [{ "term" => "tendu", "first_at" => 20 }], rows
    assert_equal 1, @log.where(user_id: 1).group(:term).having("min(\"at\") >= ?", 15).count
    assert_equal %(SELECT "term", min("at") AS "first_at" FROM "log" WHERE ("user_id" = 1) GROUP BY "term" HAVING (min("at") >= 15)),
      @log.where(user_id: 1).group(:term).select(:term, Spinoff.as(first_at, :first_at)).having("min(\"at\") >= ?", 15).sql
  end

  def test_count_of_a_column
    rows = @log.group(:user_id).select(:user_id, Spinoff.as(Spinoff.function(:count, :term), :total)).order(:user_id).all
    assert_equal [{ "user_id" => 1, "total" => 3 }, { "user_id" => 2, "total" => 1 }], rows
  end
end
