require "minitest/autorun"
require "tmpdir"
require_relative "fixtures/sequel_fixture"
require_relative "../probe/recovery_drill"

# The restore drill of docs/recovery.md on CRuby, with Sequel as the old app: the fixture
# is what Sequel makes, and Sequel still reads the restored database. probe/recovery.rb
# runs the same drill natively.
class RecoveryTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("spinoff-recovery")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def test_the_probe_fixture_is_what_sequel_makes
    sequel = SequelFixture.build(File.join(@dir, "sequel.db"))
    assert_equal SequelFixture.ruby_source(SequelFixture.dump(sequel)), File.read(File.expand_path("../probe/fixtures/sequel_app.rb", __dir__)),
                 "regenerate probe/fixtures/sequel_app.rb (see test/fixtures/sequel_fixture.rb)"
    loaded = RecoveryDrill.load_fixture(File.join(@dir, "loaded.db"))
    assert_equal SequelFixture.read(sequel), SequelFixture.read(loaded)
    sequel_db = Spinoff.sqlite(sequel)
    loaded_db = Spinoff.sqlite(loaded)
    assert_equal RecoveryDrill.snapshot(sequel_db), RecoveryDrill.snapshot(loaded_db)
  ensure
    sequel_db&.close
    loaded_db&.close
  end

  def test_drill
    lines = []
    RecoveryDrill.run(File.join(@dir, "drill")) { |line| lines << line }
    report = lines.reject { |l| l.start_with?("  ") }
    expected = [
      "wal: committed rows not checkpointed",
      "original: 17 lines, version 2, trigger: book_count 2 -> 3",
      "upgrade: migration 4 failed: NOT NULL constraint failed: books_rebuilt.isbn (Spinoff::NotNullConstraintViolation); " \
      "the database is at migration 3, and its copy from before migrating is DIR/live/app.db.pre-upgrade",
      "after failure: version 3, isbn nullable, foreign_keys=1, orphan refused",
      "after failure: integrity_check ok, foreign_key_check 0 rows, trigger book_count 2 -> 3",
      "backup equals the original: true",
      "restore dir before opening: app.db",
      "restored equals the original: true",
      "restored: integrity_check ok, foreign_key_check 0 rows, foreign_keys=1, orphan refused, old app insert ok",
      "corrected upgrade: 4, again: 4, files app.db, app.db-shm, app.db-wal, app.db.pre-upgrade",
      "upgraded: isbn NOT NULL, integrity_check ok, foreign_key_check 0 rows, foreign_keys=1, orphan refused",
      "upgraded: trigger book_count 2 -> 3, old app insert Spinoff::NotNullConstraintViolation",
      "upgraded isbns: 1=978-4-10-101001-0 2=unknown 3=unknown 4=unknown"
    ]
    assert_equal expected, report
    assert_includes lines, "  books: 4, 3, 'Notes', X'0057414CFF', NULL" # the row that was only in the WAL
  end

  # The old app, Sequel itself, reads the restored copy: at its newest migration, with
  # every row, the WAL-only one included.
  def test_sequel_reads_the_restored_database
    RecoveryDrill.run(File.join(@dir, "drill")) { |_| nil }
    pre = File.join(@dir, "drill", "restore", "app.db.pre-upgrade") # the copy taken before the corrected upgrade
    restored = File.join(@dir, "check.db")
    FileUtils.cp(pre, restored)
    seen = SequelFixture.read(restored)
    assert seen["current"]
    assert_equal ["夏目漱石", "Zoë Ångström", "Ada Lovelace"], seen["authors"].map { |a| a[:name] }
    assert_equal [nil, "Writes about ✓ & ünïcode", "écrit en WAL"], seen["authors"].map { |a| a[:bio] }
    assert_equal [SequelFixture::COVER, nil, SequelFixture::TINY, "\x00WAL\xff".b], seen["books"].map { |b| b[:cover] }
  end

  def test_two_migrators_apply_each_migration_once
    results = RecoveryDrill.race(File.join(@dir, "race"), 5)
    assert_equal ["a=5 b=5 version=5 log_rows=1 isbn=NOT NULL"] * 5, results
  end
end
