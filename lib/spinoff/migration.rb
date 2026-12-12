# frozen_string_literal: true

# Migrations, one file each as in Sequel, that compile into the app:
#
#   # db/migrations/001_create_users.rb
#   Spinoff.migration(1) do |schema|
#     schema.create_table(:users) { |t| t.primary_key :id; t.string :name }
#   end
#
#   # db/migrations.rb: a native binary has no directory to read, so this names the files
#   require_relative "migrations/001_create_users"
#   require_relative "migrations/002_add_avatar"
#
#   Spinoff::Migrator.run(DB, Spinoff.migrations)   # => 2
#
# Migrator.missing(directory) lists the files that index forgot, for the app's tests.
#
# The version lives where Sequel's IntegerMigrator keeps it, schema_info.version, so a
# database first migrated by Sequel carries on: give each Sequel migration file's number
# to the matching Spinoff migration and only the newer ones run. Migrations only go up.
module Spinoff
  class MigrationError < StandardError
  end

  # One numbered schema change. The block receives a Spinoff::Schema.
  class Migration
    attr_reader :version

    def initialize(version, &up)
      @version = version
      @up = up
    end

    def apply(schema)
      @up.call(schema)
      nil
    end
  end

  @migrations = []

  # Registers the migration a file holds. Its number is the file's, and the order they run in.
  def self.migration(version, &up)
    migration = Migration.new(version, &up)
    @migrations << migration
    migration
  end

  # Every migration registered so far, in the order their files were required.
  def self.migrations = @migrations

  module Migrator
    # The migration files in directory (001_name.rb) whose number is not among migrations: ones
    # the index does not require, so a compiled app would skip them. An app's tests check
    # that this is empty.
    def self.missing(directory, migrations = Spinoff.migrations)
      versions = migrations.map { |m| m.version }
      files = Dir.children(directory).select { |name| name.match?(/\A\d+_.+\.rb\z/) }
      files.reject { |name| versions.include?(name.to_i) }.sort
    end

    # The database's schema_info version; 0 when it has none yet.
    def self.current(db)
      return 0 if db[:sqlite_master].where(type: "table", name: "schema_info").empty?
      db[:schema_info].get(:version) || 0
    end

    def self.latest(migrations)
      latest = 0
      migrations.each { |m| latest = m.version if m.version > latest }
      latest
    end

    # True when the database was migrated past the newest migration this app knows,
    # by a newer release: running this one against it would be unsafe.
    def self.ahead?(db, migrations) = current(db) > latest(migrations)

    # Applies, in version order, each migration newer than the database, up to target
    # (default: all). Each runs in its own immediate transaction with its version bump,
    # after reading the version again, so a second process running the same migrations
    # at the same time waits and skips what the first committed (give both a busy_timeout
    # longer than the slowest migration). Returns the version the database is at afterwards.
    #
    # Migrations only go up; the way back is a backup. With backup: a path that does not
    # exist yet, and at least one migration pending, a consistent copy of the database is
    # written there first (VACUUM INTO); when a migration then fails, the MigrationError
    # names that copy, so the operator knows what to restore. Nothing pending, no copy.
    def self.run(db, migrations, target: nil, backup: nil)
      ordered = migrations.sort_by { |m| m.version }
      check_versions(ordered)
      version = current(db)
      newest = latest(ordered)
      if version > newest
        raise MigrationError, "database is at migration #{version}, this app has up to #{newest}"
      end
      if target && target < version
        raise MigrationError, "database is at migration #{version}; migrating down to #{target} is not supported"
      end
      pending = ordered.select { |m| m.version > version && (target.nil? || m.version <= target) }
      return version if pending.empty?
      back_up(db, backup) if backup
      create_schema_info(db)
      enforced = db.single_value("PRAGMA foreign_keys", []) == 1
      db.run("PRAGMA foreign_keys = OFF") if enforced
      pending.each do |migration|
        begin
          # Immediate, and the version read again inside: another process running the same
          # migrations waits here, then skips what the first one committed.
          db.transaction(immediate: true) do
            version = current(db)
            if migration.version > version
              migration.apply(Schema.new(db))
              check_references(db, migration) if enforced
              db[:schema_info].update(version: migration.version)
            end
          end
        rescue StandardError => e
          raise e unless backup
          raise MigrationError, "migration #{migration.version} failed: #{e.message} (#{e.class}); " \
                                "the database is at migration #{current(db)}, and its copy from before migrating is #{backup}"
        end
        version = migration.version if migration.version > version
      end
      version
    ensure
      db.run("PRAGMA foreign_keys = ON") if enforced
    end

    # Foreign keys are off while migrations run, as SQLite advises for rebuilding a table: with
    # them on, dropping the old one would delete or refuse the rows that refer to it. So each
    # migration is checked as a whole before it is committed.
    def self.check_references(db, migration)
      broken = []
      db.each_values("PRAGMA foreign_key_check", []) { |row| broken << "#{row[0]} row #{row[1]} refers to no #{row[2]}" }
      return if broken.empty?
      raise ForeignKeyConstraintViolation, "migration #{migration.version}: #{broken.first(3).join("; ")}"
    end

    # A consistent copy of the whole database at path, which must not exist yet.
    def self.back_up(db, path)
      raise MigrationError, "backup path already exists: #{path}" if File.exist?(path)
      db.write("VACUUM INTO ?", [path])
      nil
    end

    def self.check_versions(ordered)
      previous = 0
      ordered.each do |migration|
        if migration.version <= previous
          raise MigrationError, "migration versions must be positive and unique: #{migration.version}"
        end
        previous = migration.version
      end
    end

    # Sequel's own table: one row, one integer column. Immediate, so two processes
    # migrating a new database at once create it once.
    def self.create_schema_info(db)
      db.transaction(immediate: true) do
        if db[:sqlite_master].where(type: "table", name: "schema_info").empty?
          db.run(%(CREATE TABLE "schema_info" ("version" integer DEFAULT (0) NOT NULL)))
        end
        db[:schema_info].insert(version: 0) if db[:schema_info].empty?
      end
    end
  end
end
