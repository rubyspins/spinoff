require "minitest/autorun"
require "json"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"

# JSON the database writes, on both databases: the same rows Query gives, as text.
module JsonQueryTests
  BODY = "say \"hi\" \\ \n\t\u0001 / é 山 😀 '?' $1"

  def build
    @db.create_table(:json_users) do |t|
      t.primary_key :id
      t.string :name
    end
    @db.create_table(:json_posts) do |t|
      t.primary_key :id
      t.integer :user_id
      t.text :body
      t.float :score
    end
    2.times { |i| @db[:json_users].insert(name: "user#{i + 1}") }
    @db[:json_posts].insert(user_id: 1, body: BODY, score: 1.5)
    @db[:json_posts].insert(user_id: 2, body: nil, score: nil)
    @db[:json_posts].insert(user_id: 1, body: "third", score: 2.25)
  end

  def posts
    Spinoff.from(:json_posts).join(:json_users, id: :user_id).order(Spinoff.desc(Spinoff.qualify(:json_posts, :id)))
      .select({ json_posts: %i[id body score], json_users: { name: :author } })
  end

  def test_all_is_what_the_rows_generate
    text = posts.json_query("posts").all(@db)
    assert_equal({ "posts" => posts.query.all(@db) }, JSON.parse(text))
    assert_equal %w[id body score author], JSON.parse(text)["posts"][0].keys
    assert text.start_with?('{"posts":[{"id":3,"body":"third",'), text
    assert_equal Encoding::UTF_8, text.encoding
    assert_equal '{"posts":[]}', posts.limit(0).json_query("posts").all(@db)
  end

  def test_first_takes_values_and_is_nil_without_a_row
    one = posts.where(json_posts: { id: Spinoff::ARG }).json_query("post")
    assert_equal BODY, JSON.parse(one.first(@db, 1)).dig("post", "body")
    assert_equal 2, JSON.parse(one.first(@db, 2)).dig("post", "id")
    assert_nil one.first(@db, 9)
    assert_raises(ArgumentError) { one.first(@db) }
    listed = posts.where(json_posts: { id: Spinoff::LIST }).json_query("posts")
    assert_equal [3, 1], JSON.parse(listed.all(@db, [1, 3]))["posts"].map { |post| post["id"] }
  end

  def test_names_are_written_safely
    odd = Spinoff.from(:json_posts).where(id: 1).select(Spinoff.as(:id, "it's \"odd\" ?"))
    assert_equal({ "a'b\"?" => { "it's \"odd\" ?" => 1 } }, JSON.parse(odd.json_query("a'b\"?").first(@db)))
  end

  def test_columns_need_names
    from = Spinoff.from(:json_posts)
    assert_raises(ArgumentError) { from.json_query("posts") }
    assert_raises(ArgumentError) { from.select(json_posts: :*).json_query("posts") }
    assert_raises(ArgumentError) { from.select(Spinoff.function(:count)).json_query("posts") }
    assert_raises(ArgumentError) { from.select(json_posts: :id, json_users: :id).json_query("posts") }
    assert_equal '{"n":{"n":3}}', from.select(Spinoff.function(:count).as(:n)).json_query("n").first(@db)
  end
end

class JsonQueryTest < Minitest::Test
  include JsonQueryTests

  def setup
    @db = Spinoff.sqlite(":memory:")
    build
  end

  def teardown = @db.close
end

class PostgresJsonQueryTest < Minitest::Test
  include JsonQueryTests

  def setup
    url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if url.empty?
    @db = Spinoff.postgres(url)
    clean
    build
  end

  def teardown
    return if @db.nil?

    clean
    @db.close
  end

  def clean = @db.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS json_posts, json_users")

  def test_one_query_serves_both_databases
    lite = Spinoff.sqlite(":memory:")
    lite.create_table(:json_posts) do |t|
      t.primary_key :id
      t.text :body
    end
    lite[:json_posts].insert(body: "third")
    query = Spinoff.from(:json_posts).where(body: "third").select(:body).json_query("post")
    2.times { assert_equal [query.first(lite)] * 2, [query.first(@db), query.first(lite)] }
    lite.close
  end
end
