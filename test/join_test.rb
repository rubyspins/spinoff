require "minitest/autorun"
require_relative "../lib/spinoff"

class JoinTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
    @db.run("CREATE TABLE tracks (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, visibility TEXT, created_at INTEGER)")
    @db.run("CREATE TABLE plays (track_id INTEGER, n INTEGER)")
    @db[:users].insert(name: "Aya")
    @db[:users].insert(name: "Ben")
    @db[:tracks].insert(user_id: 1, title: "Adagio", visibility: "public", created_at: 10)
    @db[:tracks].insert(user_id: 2, title: "Barre", visibility: "public", created_at: 20)
    @db[:tracks].insert(user_id: 2, title: "Mine", visibility: "private", created_at: 30)
    @db[:tracks].insert(user_id: 9, title: "Orphan", visibility: "public", created_at: 40)
    @db[:plays].insert(track_id: 2, n: 5)
    @tracks = @db[:tracks]
  end

  def test_inner_join_with_qualified_select_where_and_order
    rows = @tracks.join(:users, id: :user_id)
                  .where(Spinoff.qualify(:tracks, :visibility) => "public")
                  .order(Spinoff.desc(Spinoff.qualify(:tracks, :created_at)))
                  .select(Spinoff.all_columns(:tracks), Spinoff.as(Spinoff.qualify(:users, :name), :owner_name))
                  .all
    assert_equal [%w[Barre Ben], %w[Adagio Aya]], rows.map { |r| [r["title"], r["owner_name"]] }
    assert_equal 2, rows.first["user_id"]
  end

  def test_left_join_keeps_unmatched_rows_and_chains_on_the_last_table
    titles = @tracks.left_join(:users, id: :user_id).where(Spinoff.qualify(:users, :id) => nil).select_map(:title)
    assert_equal ["Orphan"], titles
    chained = @db[:users].join(:tracks, user_id: :id).join(:plays, track_id: :id)
    assert_equal %(SELECT "name", "n" FROM "users" INNER JOIN "tracks" ON ("tracks"."user_id" = "users"."id") ) +
                 %(INNER JOIN "plays" ON ("plays"."track_id" = "tracks"."id")),
                 chained.select(:name, :n).sql
    assert_equal [{"name" => "Ben", "n" => 5}], chained.select(:name, :n).all
    assert_equal 1, chained.count
  end

  def test_update_and_delete_refuse_joins
    joined = @tracks.join(:users, id: :user_id)
    assert_raises(ArgumentError) { joined.update(title: "x") }
    assert_raises(ArgumentError) { joined.delete }
  end
end
