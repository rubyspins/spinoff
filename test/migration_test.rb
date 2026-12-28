require "minitest/autorun"
require "tmpdir"
require_relative "../lib/spinoff"

class MigrationTest < Minitest::Test
  MIGRATIONS = [
    Spinoff::Migration.new(1) do |schema|
      schema.create_table(:users) do |t|
        t.primary_key :id
        t.string :name, null: false
      end
    end,
    Spinoff::Migration.new(3) { |schema| schema.add_column(:users, :score, :integer, null: false, default: 0) },
    Spinoff::Migration.new(2) { |schema| schema[:users].insert(name: "seed") }
  ].freeze

  def setup = @db = Spinoff.sqlite(":memory:")

  def test_runs_in_version_order_and_records_the_version
    assert_equal 0, Spinoff::Migrator.current(@db)
    assert_equal 3, Spinoff::Migrator.run(@db, MIGRATIONS)
    assert_equal 3, Spinoff::Migrator.current(@db)
    assert_equal [{ "name" => "seed", "score" => 0 }], @db[:users].select(:name, :score).all
    assert_equal 3, Spinoff::Migrator.run(@db, MIGRATIONS) # nothing left to run
    assert_equal 1, @db[:users].count
    assert_equal 1, @db[:schema_info].count
  end

  def test_target_stops_early
    assert_equal 2, Spinoff::Migrator.run(@db, MIGRATIONS, target: 2)
    assert_equal 3, Spinoff::Migrator.run(@db, MIGRATIONS)
    assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(@db, MIGRATIONS, target: 1) }
  end

  def test_failed_migration_rolls_back_and_keeps_the_version
    broken = MIGRATIONS + [Spinoff::Migration.new(4) do |schema|
      schema.add_column(:users, :temp, :string)
      schema.run("NOT SQL")
    end]
    assert_raises(Spinoff::SQLiteError) { Spinoff::Migrator.run(@db, broken) }
    assert_equal 3, Spinoff::Migrator.current(@db)
    refute_includes @db[:users].first.keys, "temp"
  end

  # A database that Sequel migrated: schema_info exists with Sequel's DDL and version.
  def test_continues_a_sequel_migrated_database
    @db.run("CREATE TABLE `schema_info` (`version` integer DEFAULT (0) NOT NULL)")
    @db.run("INSERT INTO schema_info (version) VALUES (2)")
    @db.run("CREATE TABLE `users` (`id` integer NOT NULL PRIMARY KEY AUTOINCREMENT, `name` varchar(255) NOT NULL)")
    assert_equal 3, Spinoff::Migrator.run(@db, MIGRATIONS)
    assert_equal 0, @db[:users].count # 1 and 2 were Sequel's, so the seed did not run again
    @db[:users].insert(name: "new")
    assert_equal 0, @db[:users].get(:score) # 3 added the column
  end

  def test_refuses_a_database_ahead_of_the_app
    Spinoff::Migrator.run(@db, MIGRATIONS)
    older = MIGRATIONS.first(1)
    assert Spinoff::Migrator.ahead?(@db, older)
    refute Spinoff::Migrator.ahead?(@db, MIGRATIONS)
    error = assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(@db, older) }
    assert_equal "database is at migration 3, this app has up to 1", error.message
  end

  def test_rejects_duplicate_versions
    assert_raises(Spinoff::MigrationError) do
      Spinoff::Migrator.run(@db, [Spinoff::Migration.new(1) { |_| nil }, Spinoff::Migration.new(1) { |_| nil }])
    end
  end

  def test_backup_is_written_before_pending_migrations_only
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite(File.join(dir, "app.db"))
      Spinoff::Migrator.run(db, MIGRATIONS, target: 2)
      backup = File.join(dir, "app.db.pre-3")
      assert_equal 3, Spinoff::Migrator.run(db, MIGRATIONS, backup:)
      copy = Spinoff.sqlite(backup)
      assert_equal 2, Spinoff::Migrator.current(copy)          # the copy is from before migrating
      refute_includes copy[:users].first.keys, "score"
      unused = File.join(dir, "app.db.pre-4")
      assert_equal 3, Spinoff::Migrator.run(db, MIGRATIONS, backup: unused)
      refute File.exist?(unused)                               # nothing pending, no copy
    end
  end

  def test_backup_refuses_an_existing_path
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite(File.join(dir, "app.db"))
      taken = File.join(dir, "taken")
      File.write(taken, "x")
      error = assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(db, MIGRATIONS, backup: taken) }
      assert_match(/already exists/, error.message)
      assert_equal 0, Spinoff::Migrator.current(db)
    end
  end

  def test_a_failed_migration_names_the_backup
    Dir.mktmpdir do |dir|
      db = Spinoff.sqlite(File.join(dir, "app.db"))
      Spinoff::Migrator.run(db, MIGRATIONS)
      broken = MIGRATIONS + [Spinoff::Migration.new(4) { |schema| schema.run("NOT SQL") }]
      backup = File.join(dir, "app.db.pre-4")
      error = assert_raises(Spinoff::MigrationError) { Spinoff::Migrator.run(db, broken, backup:) }
      assert_match(/migration 4 failed: .*the database is at migration 3, and its copy from before migrating is #{Regexp.escape(backup)}/, error.message)
      assert_equal 3, Spinoff::Migrator.current(Spinoff.sqlite(backup))
    end
  end

  # One file per migration, required by an index in any order.
  def test_migration_files
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "002_add_score.rb"), <<~RUBY)
        Spinoff.migration(2) { |schema| schema.add_column(:users, :score, :integer) }
      RUBY
      File.write(File.join(dir, "001_create_users.rb"), <<~RUBY)
        Spinoff.migration(1) { |schema| schema.create_table(:users) { |t| t.primary_key :id } }
      RUBY
      File.write(File.join(dir, "README.md"), "not a migration")
      assert_equal %w[001_create_users.rb 002_add_score.rb], Spinoff::Migrator.missing(dir)
      require File.join(dir, "002_add_score.rb")
      assert_equal ["001_create_users.rb"], Spinoff::Migrator.missing(dir)
      require File.join(dir, "001_create_users.rb")
      assert_empty Spinoff::Migrator.missing(dir)
      assert_equal 2, Spinoff::Migrator.run(@db, Spinoff.migrations)
      @db[:users].insert(score: 3)
      assert_equal [{ "id" => 1, "score" => 3 }], @db[:users].all
    end
  ensure
    Spinoff.migrations.clear
  end
end
