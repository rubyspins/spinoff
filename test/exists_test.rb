require "minitest/autorun"
require_relative "../lib/spinoff"

# empty? and any? ask for one row of the dataset's own tables, not of a subquery around it.
class ExistsTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.create_table(:users) do |t|
      t.primary_key :id
      t.text :name
    end
    @db.create_table(:memberships) do |t|
      t.integer :room_id
      t.integer :user_id
    end
    @db.add_index(:memberships, [:room_id, :user_id], unique: true, name: "member")
    @db[:users].insert(name: "Aya")
    @db[:memberships].insert(room_id: 1, user_id: 1)
    @members = @db[:memberships]
  end

  def test_a_plain_dataset_selects_one_from_its_table
    mine = @members.where(room_id: 1, user_id: 1).order(Spinoff.lit("user_id + ?", 1))
    assert_equal %(SELECT 1 FROM "memberships" WHERE ("room_id" = ? AND "user_id" = ?) LIMIT 1), mine.exists_sql
    assert_equal [1, 1], mine.exists_binds
    assert mine.any?
    assert @members.where(room_id: 2).empty?
  end

  def test_the_plan_searches_the_index_without_a_subquery
    mine = @members.where(room_id: 1, user_id: 1)
    plan = @db.fetch_all("EXPLAIN QUERY PLAN #{mine.exists_sql}", mine.exists_binds).map { |row| row["detail"] }
    assert_equal 1, plan.size
    assert_match(/\ASEARCH memberships USING COVERING INDEX member/, plan.first)
  end

  def test_joins_stay_in_the_direct_query
    joined = @members.join(:users, id: :user_id).where(Spinoff.qualify(:users, :name) => "Aya")
    refute_includes joined.exists_sql, "_spinoff"
    assert joined.any?
  end

  def test_what_changes_the_rows_keeps_the_subquery
    none = @members.where(room_id: 9)
    [@members.group(:room_id), @members.limit(0), @members.offset(1), @members.union(none),
     none.select(Spinoff.function(:max, :user_id))].each do |dataset|
      assert_includes dataset.exists_sql, "_spinoff"
    end
    assert @members.limit(0).empty?
    assert @members.offset(1).empty?
    assert none.select(Spinoff.function(:max, :user_id)).any?, "an aggregate has a row even over no rows"
    assert none.group(:room_id).empty?
  end
end
