# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/model"

# What PostgreSQL has and SQLite doesn't: arrays, jsonb, row locks, schemas, notifications.
class PostgresFeaturesTest < Minitest::Test
  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    @db = Spinoff.postgres(@url)
    clean
    @db.create_table(:pg_ft_items) do |t|
      t.uuid :id, primary_key: true, default: Spinoff.lit("gen_random_uuid()")
      t.string :name
      t.array :tags, :text, null: false, default: []
      t.array :scores, :integer
      t.jsonb :data, default: {}
      t.timestamptz :at
      t.column :address, Spinoff.lit("inet")
      t.index :tags, using: :gin
    end
    @items = @db[:pg_ft_items]
  end

  def teardown
    return if @db.nil?

    clean
    @db.close
  end

  def clean = @db.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS pg_ft_items; DROP SCHEMA IF EXISTS spinoff_ft CASCADE")

  def test_values_in_select_and_join
    @items.multi_insert([{ name: "Pen", scores: [1] }, { name: "Ink", scores: [2] }])
    size = Spinoff.case({ { name: "Pen" } => "small" }, "big").as(:size)
    same = Spinoff.from(:pg_ft_items).where(name: "Pen").select(Spinoff.function(:count)).as(:pens)
    assert_equal [["Ink", "big", 1], ["Pen", "small", 1]], @items.where(name: %w[Pen Ink]).order(:name).select_rows(:name, size, same)
    joined = @items.join(:pg_ft_items, { id: :id, name: Spinoff.lit("?", "Pen") }, table_alias: :pen)
    assert_equal ["Pen"], joined.where(pen: { name: %w[Pen Ink] }).select_map(pen: :name)
    assert joined.any?
  end

  def test_create_table_that_may_be_there_and_what_is_for_sqlite
    2.times do
      @db.create_table?(:pg_ft_items) do |t|
        t.string :name
        t.index :name
      end
    end
    assert_equal 0, @items.count
    assert_raises(ArgumentError) { @db.user_version }
    assert_raises(ArgumentError) { @db.user_version = 1 }
    assert_raises(ArgumentError) { @db.without_foreign_keys { nil } }
    assert_raises(ArgumentError) { @db.foreign_key_violations }
  end

  def test_values_go_in_and_come_back
    tags = ["a b", "q\"\\", "", nil, "NULL"]
    at = Time.utc(2026, 12, 22, 10, 30)
    id = @items.insert(name: "Pen", tags:, scores: [1, nil, 3], data: { kind: "pen", sizes: [1, 2] }, at:, address: "10.0.0.1")
    row = @items.where(id:).first
    assert_equal tags, Spinoff.array(row["tags"])
    assert_equal [1, nil, 3], Spinoff.array(row["scores"], :integer)
    assert_equal({ "kind" => "pen", "sizes" => [1, 2] }, JSON.parse(row["data"]))
    assert_equal at, Spinoff.time(row["at"])
    assert_equal "10.0.0.1", row["address"]

    @items.where(id:).update(tags: [], data: Spinoff.json([1, "x"]))
    row = @items.where(id:).first
    assert_equal ["{}", '[1, "x"]'], [row["tags"], row["data"]]
  end

  def test_times_read_as_they_were_written
    @db.run("DROP TABLE IF EXISTS pg_ft_times")
    @db.create_table(:pg_ft_times) do |t|
      t.datetime :at
      t.timestamptz :tz
    end
    times = @db[:pg_ft_times]
    [0, 104_070, 500_000, 1, 999_999].each do |micros|
      text = Spinoff.timestamp(Time.utc(2026, 1, 2, 3, 4, 5, micros))
      times.delete
      times.insert(at: text, tz: text)
      assert_equal [text, "#{text}+00"], times.select_rows(:at, :tz).first
      assert_equal text, @db.connection.exec_params("SELECT at FROM pg_ft_times").first["at"]
    end
    times.update(at: "infinity", tz: nil)
    assert_equal ["infinity", nil], times.select_rows(:at, :tz).first
    @db.drop_table(:pg_ft_times)
  end

  def test_defaults
    @items.insert(name: "Pen")
    assert_equal ["{}", "{}"], @items.select_rows(:tags, :data).first
  end

  def test_conditions
    @items.insert(name: "Pen", tags: %w[new red], data: { kind: "pen", at: { city: "Kyiv" }, list: ["x"] })
    @items.insert(name: "ink", tags: %w[red], data: { kind: "ink" })
    assert_equal ["Pen"], @items.where(Spinoff.contains(:tags, ["new"])).select_map(:name)
    assert_equal ["ink"], @items.where(Spinoff.contains(:data, { kind: "ink" })).select_map(:name)
    assert_equal ["Pen"], @items.where(Spinoff.contains(:data, { list: ["x"] })).select_map(:name)
    city = Spinoff.json_at(:data, :at, :city)
    assert_equal ["Pen"], @items.where(city => "Kyiv").select_map(:name)
    assert_equal ["x"], @items.where(name: "Pen").select_map(Spinoff.json_at(:data, :list, 0))
    assert_equal ["Pen"], @items.where(Spinoff.ilike(:name, "pE%")).select_map(:name)
    assert_equal 0, @items.where(Spinoff.like(:name, "pE%")).count
    ids = @items.select_map(:id)
    assert_equal 2, Spinoff.from(:pg_ft_items).where(id: Spinoff::LIST).query.count(@db, ids)
    assert_equal 1, Spinoff.from(:pg_ft_items).exclude(name: Spinoff::LIST).query.count(@db, ["Pen"])
  end

  def test_portable_expressions
    @db.run("DROP TABLE IF EXISTS pg_ft_hits")
    @db.create_table(:pg_ft_hits) do |t|
      t.string :name, primary_key: true
      t.integer :n
      t.integer :top
    end
    hits = @db[:pg_ft_hits]
    add = hits.insert_conflict(target: [:name], update: { n: Spinoff[:n] + Spinoff.excluded(:n), top: Spinoff.function(:max, Spinoff[:n], 3) },
      update_where: Spinoff[:n] < 100)
    2.times { add.insert(name: "a", n: 2) }
    assert_equal [4, 3], hits.select_rows(:n, :top).first
    hits.insert(name: "b", n: 9)
    both = Spinoff.from(:pg_ft_hits).group(:top).having(Spinoff.function(:count).filter(name: Spinoff::LIST) => Spinoff::ARG).select(:top).query
    assert_equal [3], both.select_map(@db, %w[a x], 1)
    assert_equal :postgres, @db.database_type
    @db.drop_table(:pg_ft_hits)
  end

  def test_row_locks
    2.times { |n| @items.insert(name: "job#{n}") }
    other = Spinoff.postgres(@url)
    jobs = other[:pg_ft_items].order(:name)
    @db.transaction do
      assert_equal "job0", @items.order(:name).for_update.first["name"]
      assert_equal "job1", other.transaction { jobs.for_update.skip_locked.first["name"] }
      assert_raises(Spinoff::DatabaseBusy) { other.transaction { jobs.for_update.nowait.first } }
      assert_equal 1, other.transaction { jobs.for_share.skip_locked.count }
    end
    assert_equal "job0", other.transaction { jobs.for_update.nowait.first["name"] }
    assert_match(/ORDER BY "name" LIMIT 1 FOR UPDATE SKIP LOCKED\z/, jobs.limit(1).for_update.skip_locked.sql)
    assert_raises(ArgumentError) { Spinoff.from(:pg_ft_items).for_update.query }
  ensure
    other&.close
  end

  def test_advisory_locks
    other = Spinoff.postgres(@url)
    other.run("SET lock_timeout = 100")
    [["signup", :signup, "other"], [7, 7, 8]].each do |key, same, different|
      @db.transaction do
        assert_nil @db.advisory_lock(key)
        @db.transaction { @db.advisory_lock(key) }
        assert_raises(Spinoff::DatabaseBusy) { other.transaction { other.advisory_lock(same) } }
        other.transaction { other.advisory_lock(different) }
      end
      other.transaction { other.advisory_lock(same) }
      @db.transaction(rollback: true) { @db.advisory_lock(key) }
      other.transaction { other.advisory_lock(same) }
    end
    assert_raises(ArgumentError) { @db.advisory_lock("signup") }
  ensure
    other&.close
  end

  # Looking and then writing, from many connections at once.
  def test_an_advisory_lock_lets_one_in_at_a_time
    threads = Array.new(8) do
      Thread.new do
        db = Spinoff.postgres(@url)
        10.times do
          db.transaction do
            db.advisory_lock("pg_ft count")
            db[:pg_ft_items].insert(name: "n#{db[:pg_ft_items].count}")
          end
        end
      ensure
        db&.close
      end
    end
    threads.each(&:join)
    assert_equal 80, @items.select_map(:name).uniq.size
  end

  def test_a_table_in_another_schema
    @db.run("CREATE SCHEMA spinoff_ft")
    users = Spinoff.qualify(:spinoff_ft, :users)
    refute @db.table_exists?(users)
    @db.create_table(users) do |t|
      t.primary_key :id
      t.string :name
      t.index :name
    end
    assert @db.table_exists?(users)
    ds = @db[users]
    assert_equal 1, ds.insert(name: "Aya")
    assert_equal 1, ds.where(name: "Aya").update(name: "Bo")
    assert ds.any?
    assert_equal ["Bo"], Spinoff.from(users).where(id: Spinoff::ARG).select(:name).query.select_map(@db, 1)

    @items.insert(name: "Bo")
    assert_equal ["Bo"], @items.join(users, name: :name).select_map(Spinoff.qualify(users, :name))
    assert_equal ["Bo"], ds.join(:pg_ft_items, { name: :name }, table_alias: :i).select_map(i: :name)

    schema = Spinoff::Schema.new(@db)
    schema.add_column(users, :age, :integer)
    schema.drop_index(users, :name)
    schema.add_index(users, %i[name age])
    assert_equal %w[users_name_age_index users_pkey], @db[:pg_indexes].where(schemaname: "spinoff_ft").order(:indexname).select_map(:indexname)
    @db.drop_table(users)
    refute @db.table_exists?(users)
  end

  def test_the_dump_keeps_these_types
    code = Spinoff::Schema.dump(@db)
    ['t.uuid :id, null: false, default: Spinoff.lit("gen_random_uuid()"), primary_key: true', "t.array :tags, :text, null: false, default: \"{}\"",
     "t.array :scores, :integer", 't.jsonb :data, default: "{}"', "t.timestamptz :at", "USING gin"].each { |line| assert_includes code, line }
  end

  class Item < Spinoff::Model
    class << self
      attr_accessor :db
    end
    table :pg_ft_items
    column :id, :string, null: false
    column :name, :string
    column :tags, :text_array, null: false, default: []
    column :scores, :integer_array
    column :data, :json
    column :at, :datetime
    column :address, :string
  end
  Spinoff::Model.subclasses_seen.delete(Item) # Model.problems in the SQLite tests reads the list

  def test_ids_of_their_own
    @db.run("CREATE SCHEMA spinoff_ft; DROP TABLE IF EXISTS pg_ft_seq")
    [:pg_ft_seq, Spinoff.qualify(:spinoff_ft, :seq)].each do |table|
      @db.create_table(table) do |t|
        t.primary_key :id
        t.integer :n
      end
      rows = @db[table]
      rows.insert(id: 7, n: 1)
      assert_nil @db.reset_primary_key_sequence(table)
      assert_equal 8, rows.insert(n: 2)
      @db.write("INSERT INTO #{Spinoff.quote(table)} (n) VALUES (?)", [3])
      assert_equal 9, @db.last_insert_id
      rows.delete
      @db.reset_primary_key_sequence(table)
      assert_equal 1, rows.insert(n: 4)
    end
    assert_nil @db.reset_primary_key_sequence(:pg_ft_items)
    @db.drop_table(:pg_ft_seq)
  end

  def test_a_model
    Item.db = @db
    id = @items.insert(name: "Pen", tags: ["a b"], scores: [3])
    item = @db.transaction { Item.where(id:).for_update.first }
    assert_equal [["a b"], [3]], [item.tags, item.scores]
    item.update(tags: ["x", "y z"], scores: nil)
    assert_equal ["x", "y z"], Item.where(id:).first.tags
    item.tags = "x"
    refute item.valid?
  end

  def test_notifications
    other = Spinoff.postgres(@url)
    sender = Thread.new do
      sleep 0.2
      other.transaction { other.notify(:pg_ft, "héllo") }
      other.notify("Other", nil)
    end
    got = []
    channel = @db.listen([:pg_ft, "Other"], timeout: 5) { |name, pid, payload| got << [name, pid.positive?, payload] }
    sender.join
    assert_equal "pg_ft", channel
    assert_equal [["pg_ft", true, "héllo"]], got
    assert_nil @db.listen(:pg_ft, timeout: 0.05), "nothing is left from before"

    calls = 0
    assert_nil @db.listen(:pg_ft, timeout: 0.01, loop: -> { (calls += 1) == 3 ? :stop : nil }) { flunk }
    assert_equal 3, calls

    sender = Thread.new do
      sleep 0.1
      3.times { |n| other.notify(:pg_ft, n) }
    end
    seen = []
    @db.listen(:pg_ft, loop: true) do |_name, _pid, payload|
      seen << payload
      break if seen.size == 3
    end
    sender.join
    assert_equal %w[0 1 2], seen
    assert_equal 1, @db.single_value("SELECT 1", [])
    assert_raises(ArgumentError) { @db.transaction { @db.listen(:pg_ft) } }
    assert_raises(ArgumentError) { @db.listen(:pg_ft, loop: true) }
  ensure
    other&.close
  end

  def test_a_refused_channel_leaves_none
    assert_raises(Spinoff::PostgresError) { @db.listen([:pg_ft, ""], timeout: 1) }
    assert_equal 0, @db.single_value("SELECT count(*) FROM pg_listening_channels()", [])
  end

  def test_listening_on_a_lost_connection
    other = Spinoff.postgres(@url)
    pid = @db.single_value("SELECT pg_backend_pid()", [])
    killer = Thread.new do
      sleep 0.2
      other.single_value("SELECT pg_terminate_backend(?)", [pid])
    end
    assert_raises(Spinoff::ConnectionLost) { @db.listen(:pg_ft, timeout: 5) }
    killer.join
    assert_equal 1, @db.single_value("SELECT 1", [])
  ensure
    other&.close
  end
end
