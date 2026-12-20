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

# Aliases, columns named by table, and constants in ON.
class JoinNamesTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    @db.run("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, role INTEGER)")
    @db.run("CREATE TABLE messages (id INTEGER PRIMARY KEY, creator_id INTEGER, body TEXT)")
    @db.run("CREATE TABLE notes (kind TEXT, record_id INTEGER, text TEXT)")
    @db[:users].insert(name: "Aya", role: 0)
    @db[:messages].insert(creator_id: 1, body: "hi")
    @db[:notes].insert(kind: "Message", record_id: 1, text: "kept")
    @db[:notes].insert(kind: "Room", record_id: 1, text: "other")
    @messages = @db[:messages]
  end

  def test_an_alias_names_the_joined_table
    dataset = @messages.join(:users, {id: :creator_id}, table_alias: :author)
                       .where(author: {role: 0})
                       .select(messages: :*, author: {name: :author_name})
    assert_equal %(SELECT "messages".*, "author"."name" AS "author_name" FROM "messages" ) +
                 %(INNER JOIN "users" AS "author" ON ("author"."id" = "messages"."creator_id") ) +
                 %(WHERE (("author"."role" = 0))), dataset.sql
    assert_equal "Aya", dataset.first["author_name"]
  end

  def test_on_takes_a_constant_and_an_earlier_table
    dataset = @messages.join(:users, id: :creator_id)
                       .left_join(:notes, kind: Spinoff.lit("'Message'"), record_id: {messages: :id})
    assert_equal [["hi", "Aya", "kept"]],
                 dataset.select_rows({messages: :body}, {users: :name, notes: :text})
    assert_raises(ArgumentError) { @messages.join(:notes, kind: Spinoff.lit("?", "Message")) }
    assert_raises(ArgumentError) { @messages.join(:notes, {record_id: :id}, as: :n) }
  end

  def test_columns_by_table_in_order_and_exclude
    assert_equal ["hi"], @messages.join(:users, id: :creator_id).order(users: [:name, :id]).select_map(messages: :body)
    assert_equal [], @messages.exclude(messages: {body: "hi"}).all
  end

  def test_a_join_with_no_condition_is_every_pair
    assert_equal 2, @messages.join(:notes, {}).count
  end
end
