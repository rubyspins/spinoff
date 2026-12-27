# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"

class PostgresMigrationTest < Minitest::Test
  def setup
    @url = ENV["SPINOFF_PG_URL"].to_s
    skip "set SPINOFF_PG_URL to run PostgreSQL tests" if @url.empty?
    @db = Spinoff.postgres(@url)
    @schema_name = "spinoff_mig_test_#{Process.pid}_#{rand(1_000_000)}"
    @db.run("CREATE SCHEMA #{Spinoff.quote(@schema_name)}")
    @db.run("SET search_path TO #{Spinoff.quote(@schema_name)}")
  end

  def teardown
    if @db && !@db.connection.bad?
      @db.run("DROP SCHEMA IF EXISTS #{Spinoff.quote(@schema_name)} CASCADE")
      @db.close
    end
  end

  def connect_same_schema
    conn = Spinoff.postgres(@url)
    conn.run("SET search_path TO #{Spinoff.quote(@schema_name)}")
    conn
  end

  def test_schema_ddl_and_migrations
    m1 = Spinoff::Migration.new(1) do |schema|
      schema.create_table(:authors) do |t|
        t.primary_key :id
        t.string :email, null: false, unique: true
        t.string :role, null: false, default: "member"
        t.boolean :active, null: false, default: true
        t.column :avatar, :blob
        t.datetime :created_at, null: false
        t.check :role_ok, role: %w[member organizer]
      end
      schema.create_table(:books) do |t|
        t.primary_key :id
        t.foreign_key :author_id, :authors, null: false, on_delete: :cascade
        t.string :title, null: false
        t.integer :pages, default: 0
        t.index [:author_id, :title], unique: true
      end
      schema.create_table(:tags) do |t|
        t.integer :book_id, null: false
        t.string :tag, null: false
        t.primary_key [:book_id, :tag]
      end
    end

    m2 = Spinoff::Migration.new(2) do |schema|
      schema.add_column(:books, :isbn, :string)
      schema[:books].where(isbn: nil).update(isbn: "unknown")
      schema.set_column_not_null(:books, :isbn)
      schema.add_index(:books, :isbn)
    end

    m3 = Spinoff::Migration.new(3) do |schema|
      schema.set_column_allow_null(:books, :isbn)
      schema.rename_column(:books, :isbn, :code)
      schema.add_column(:books, :temp_col, :integer)
      schema.drop_column(:books, :temp_col)
      schema.drop_index(:books, :isbn)
      schema.rename_table(:tags, :book_tags)
    end

    assert_equal 0, Spinoff::Migrator.current(@db)
    assert_equal 1, Spinoff::Migrator.run(@db, [m1, m2, m3], target: 1)
    assert_equal 1, Spinoff::Migrator.current(@db)

    now = Time.utc(2026, 12, 15, 10, 0, 0)
    aid = @db[:authors].insert(email: "a@example.test", avatar: Spinoff.blob("\x00\xff".b), created_at: now)
    author = @db[:authors].where(id: aid).first
    assert_equal "member", author["role"]
    assert_equal true, author["active"]
    assert_equal "\x00\xff".b, author["avatar"]

    assert_raises(Spinoff::CheckConstraintViolation) do
      @db[:authors].insert(email: "b@example.test", role: "invalid", created_at: now)
    end

    bid = @db[:books].insert(author_id: aid, title: "Botchan")
    @db[:tags].insert(book_id: bid, tag: "classic")

    assert_equal 2, Spinoff::Migrator.run(@db, [m1, m2, m3], target: 2)
    assert_equal "unknown", @db[:books].where(id: bid).get(:isbn)
    assert_raises(Spinoff::NotNullConstraintViolation) do
      @db[:books].insert(author_id: aid, title: "NoISBN")
    end

    assert_equal 3, Spinoff::Migrator.run(@db, [m1, m2, m3])
    assert_equal 3, Spinoff::Migrator.current(@db)
    assert @db.table_exists?(:book_tags)
    refute @db.table_exists?(:tags)
    @db[:books].insert(author_id: aid, title: "NullCode", code: nil)
    assert_equal 2, @db[:books].count

    # Cascade delete works through FK
    @db[:authors].where(id: aid).delete
    assert_equal 0, @db[:books].count

    # Ahead / downgrade guards
    assert Spinoff::Migrator.ahead?(@db, [m1, m2])
    assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(@db, [m1, m2]) }
    assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(@db, [m1, m2, m3], target: 1) }
  end

  def test_transactional_ddl_rolls_back_failed_migration
    m1 = Spinoff::Migration.new(1) do |schema|
      schema.create_table(:items) do |t|
        t.primary_key :id
        t.string :name
      end
      schema[:items].insert(name: nil)
    end
    m2_bad = Spinoff::Migration.new(2) do |schema|
      schema.create_table(:ghost_table) { |t| t.primary_key :id }
      schema.set_column_not_null(:items, :name) # fails: existing row has NULL name
    end

    assert_raises(Spinoff::NotNullConstraintViolation) do
      Spinoff::Migrator.run(@db, [m1, m2_bad])
    end

    assert_equal 1, Spinoff::Migrator.current(@db)
    assert @db.table_exists?(:items)
    refute @db.table_exists?(:ghost_table), "DDL inside failed migration must roll back on PostgreSQL"
  end

  def test_backup_option_is_refused_with_clear_message
    m1 = Spinoff::Migration.new(1) { |s| s.create_table(:items) { |t| t.primary_key :id } }
    err = assert_raises(Spinoff::MigrationError) do
      Spinoff::Migrator.run(@db, [m1], backup: "/tmp/should-not-create.bak")
    end
    assert_includes err.message, "operator"
    refute @db.table_exists?(:items)

    # Also refused even when no migrations are pending
    Spinoff::Migrator.run(@db, [m1])
    err2 = assert_raises(Spinoff::MigrationError) do
      Spinoff::Migrator.run(@db, [m1], backup: "/tmp/should-not-create.bak")
    end
    assert_includes err2.message, "operator"
  end

  IGNORE_CASE = "CREATE COLLATION ignore_case (provider = icu, locale = 'und-u-ks-level2', deterministic = false)"

  def test_collations
    schema = Spinoff::Schema.new(@db)
    schema.run(IGNORE_CASE)
    schema.create_table(:members) { |t| t.string :username, null: false, unique: true, collate: :ignore_case }
    schema.add_column(:members, :city, :text, collate: "C")
    @db[:members].insert(username: "Élodie", city: "b")
    @db[:members].insert(username: "bob", city: "B")
    assert_equal "Élodie", @db[:members].where(username: "éLODIE").get(:username)
    assert_equal %w[B b], @db[:members].order(:city).select_map(:city)
    assert_raises(Spinoff::UniqueConstraintViolation) { @db[:members].insert(username: "BOB") }
    assert_raises(Spinoff::PostgresError) { schema.add_column(:members, :x, :string, collate: "NOCASE") }

    schema.add_index(:members, :city)
    schema.run('CREATE INDEX "city_plain" ON "members" ("city" COLLATE "default")')
    dump = Spinoff::Schema.dump(@db)
    assert_includes dump, %(t.string :username, null: false, collate: "ignore_case"\n)
    assert_includes dump, %(t.text :city, collate: "C"\n)
    assert_includes dump, "t.index :city\n"
    assert_match(/schema.run\("CREATE INDEX city_plain .*COLLATE/, dump)

    sql = Spinoff::Schema.dump_sql(@db)
    schema.drop_table(:members)
    @db.run(sql)
    assert_equal sql, Spinoff::Schema.dump_sql(@db)
  end

  def test_advisory_lock_prevents_concurrent_deploys_from_migrating_twice
    runs = 0
    mu = Mutex.new
    migrations = [
      Spinoff::Migration.new(1) do |schema|
        mu.synchronize { runs += 1 }
        schema.create_table(:deploys) do |t|
          t.primary_key :id
          t.string :note, null: false
        end
        schema.run("SELECT pg_sleep(0.15)")
        schema[:deploys].insert(note: "applied-once")
      end,
      Spinoff::Migration.new(2) do |schema|
        mu.synchronize { runs += 1 }
        schema.add_column(:deploys, :tag, :string, default: "v2")
      end
    ]

    c1 = connect_same_schema
    c2 = connect_same_schema
    begin
      t1 = Thread.new { Spinoff::Migrator.run(c1, migrations) }
      t2 = Thread.new { Spinoff::Migrator.run(c2, migrations) }
      v1 = t1.value
      v2 = t2.value
      assert_equal 2, v1
      assert_equal 2, v2
      assert_equal 2, runs, "each migration must run exactly once across concurrent deploys"
      assert_equal 1, @db[:deploys].count
    ensure
      c1.close
      c2.close
    end
  end
end
