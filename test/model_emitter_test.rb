# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "tmpdir"
require_relative "../lib/spinoff/model_emitter"

class ModelEmitterTest < Minitest::Test
  def with_tmp_db(&)
    Dir.mktmpdir("spinoff-model-emitter-") do |dir|
      db_path = File.join(dir, "app.sqlite3")
      yield dir, db_path
    end
  end

  def migrate_sample_schema(db_path)
    db = Spinoff.sqlite(db_path)
    schema = Spinoff::Schema.new(db)
    schema.create_table(:articles) do |t|
      t.primary_key :id
      t.string :title, null: false
      t.text :body, null: false
      t.text :summary
      t.integer :views, null: false, default: 0
      t.float :rating, default: 4.5
      t.boolean :published, null: false, default: false
      t.date :published_on
      t.datetime :created_at, null: false
      t.datetime :updated_at, null: false
      t.text :tags
    end
    db.close
  end

  def test_emits_compact_declarations_and_is_stable_across_reruns
    with_tmp_db do |dir, db_path|
      migrate_sample_schema(db_path)
      model_path = File.join(dir, "article.rb")

      # Dry run writes nothing
      dry = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, superclass: "Record", require_line: nil,
        type_overrides: { tags: :json }, dry_run: true
      )
      assert dry.ok?, dry.errors.inspect
      assert dry.changed
      refute dry.wrote
      refute File.exist?(model_path)

      # Real emit writes compact model file
      first = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, superclass: "Record", require_line: nil,
        type_overrides: { tags: :json }
      )
      assert first.ok?
      assert first.changed
      assert first.wrote
      assert_equal dry.content, first.content
      assert_operator first.content.lines.size, :<, 25

      assert_includes first.content, "table :articles"
      assert_includes first.content, "timestamps"
      assert_includes first.content, "column :id, :integer"
      assert_includes first.content, "column :title, :string, null: false"
      assert_includes first.content, "column :body, :text, null: false"
      assert_includes first.content, "column :summary, :text"
      assert_includes first.content, "column :views, :integer, null: false, default: 0"
      assert_includes first.content, "column :rating, :float"
      refute_includes first.content, "default: 4.5"
      assert first.warnings.any? { |w| w.include?("float SQL default") }
      assert_includes first.content, "column :published, :boolean, null: false, default: false"
      assert_includes first.content, "column :published_on, :date"
      assert_includes first.content, "column :tags, :json"
      refute_includes first.content, "primary_key :id"

      # Rerun is byte-identical and preserves :json without needing type_overrides again
      second = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, superclass: "Record", require_line: nil
      )
      assert second.ok?
      refute second.changed
      refute second.wrote
      assert_equal first.content, second.content
    end
  end

  def test_preserves_custom_validation_associations_and_hooks
    with_tmp_db do |dir, db_path|
      migrate_sample_schema(db_path)
      model_path = File.join(dir, "article.rb")
      File.write(model_path, <<~RUBY)
        # frozen_string_literal: true

        class Article < Record
          table :articles
          column :id, :integer
          column :title, :string, null: false
          many_to_one :author, class_name: "Author", key: :author_id
          one_to_many :comments, class_name: "Comment", key: :article_id

          def validate
            errors.add(:title, "is too short") if title && title.length < 3
          end

          def before_validation
            self.title = title&.strip
          end
        end
      RUBY

      res = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, type_overrides: { tags: :json }
      )
      assert res.ok?, res.errors.inspect
      assert res.wrote
      body = File.read(model_path)
      assert_includes body, 'many_to_one :author, class_name: "Author", key: :author_id'
      assert_includes body, 'one_to_many :comments, class_name: "Comment", key: :article_id'
      assert_includes body, 'errors.add(:title, "is too short")'
      assert_includes body, "def before_validation"
      assert_includes body, "column :published_on, :date"
      assert_includes body, "column :tags, :json"
      assert_includes body, Spinoff::ModelEmitter::MARKER_START
      assert_includes body, Spinoff::ModelEmitter::MARKER_END
    end
  end

  def test_custom_and_composite_primary_keys_and_unsupported_keys
    with_tmp_db do |_dir, db_path|
      db = Spinoff.sqlite(db_path)
      db.run(<<~SQL)
        CREATE TABLE authors (code VARCHAR(40) NOT NULL PRIMARY KEY, name VARCHAR(100) NOT NULL);
        CREATE TABLE loans (book_id INTEGER NOT NULL, reader VARCHAR(60) NOT NULL, note TEXT, PRIMARY KEY (book_id, reader));
        CREATE TABLE keyless (label TEXT NOT NULL);
        CREATE TABLE bad_pk (raw BLOB NOT NULL PRIMARY KEY, label TEXT);
        CREATE TABLE bad_col (id INTEGER PRIMARY KEY, save TEXT);
      SQL
      db.close

      authors = Spinoff::ModelEmitter.introspect(db_path, :authors)
      assert authors.valid?
      assert_equal ["code"], authors.primary_key
      decl = Spinoff::ModelEmitter.render_declarations(authors)
      assert_includes decl, "primary_key :code"
      assert_includes decl, "column :code, :string, null: false, limit: 40"
      assert_includes decl, "column :name, :string, null: false, limit: 100"

      loans = Spinoff::ModelEmitter.introspect(db_path, :loans)
      assert loans.valid?
      assert_equal %w[book_id reader], loans.primary_key
      ldecl = Spinoff::ModelEmitter.render_declarations(loans)
      assert_includes ldecl, "primary_key :book_id, :reader"
      assert_includes ldecl, "column :book_id, :integer, null: false"
      assert_includes ldecl, "column :reader, :string, null: false, limit: 60"

      keyless = Spinoff::ModelEmitter.introspect(db_path, :keyless)
      refute keyless.valid?
      assert keyless.errors.any? { |e| e.include?("no primary key") }

      bad_pk = Spinoff::ModelEmitter.introspect(db_path, :bad_pk)
      refute bad_pk.valid?
      assert bad_pk.errors.any? { |e| e.include?("BLOB") }

      bad_col = Spinoff::ModelEmitter.introspect(db_path, :bad_col)
      refute bad_col.valid?
      assert bad_col.errors.any? { |e| e.include?("collides") }
    end
  end

  def test_distinguishes_ambiguous_sqlite_affinities_json_and_defaults
    with_tmp_db do |_dir, db_path|
      db = Spinoff.sqlite(db_path)
      db.run(<<~SQL)
        CREATE TABLE items (
          id INTEGER PRIMARY KEY,
          payload JSON,
          meta TEXT CHECK (json_valid(meta)),
          amount NUMERIC DEFAULT (0),
          raw_col,
          custom_id UUID,
          created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
          status VARCHAR(30) NOT NULL DEFAULT ('open'),
          active BOOLEAN NOT NULL DEFAULT (1)
        );
      SQL
      db.close

      schema = Spinoff::ModelEmitter.introspect(db_path, :items)
      assert schema.valid?, schema.errors.inspect
      by_name = schema.columns.each_with_object({}) { |c, h| h[c.name] = c }

      assert_equal :json, by_name["payload"].type
      assert by_name["payload"].ambiguous?
      assert_equal :json, by_name["meta"].type
      assert by_name["meta"].ambiguous?
      assert_equal :float, by_name["amount"].type
      assert by_name["amount"].ambiguous?
      assert by_name["raw_col"].ambiguous?
      assert by_name["custom_id"].ambiguous?
      assert_equal "open", by_name["status"].default
      assert_equal true, by_name["active"].default
      assert_nil by_name["created_at"].default
      assert_includes by_name["created_at"].default_warning, "CURRENT_TIMESTAMP"
      refute by_name["status"].ambiguous?
      refute by_name["active"].ambiguous?

      # Shared descriptor shape matches Spinoff::ModelColumn and Road::ResourceField
      assert_equal({ name: "status", type: :string, null: false, default: "open", limit: 30 }, by_name["status"].to_h)
    end
  end

  def test_reads_a_table_that_rails_made
    with_tmp_db do |dir, db_path|
      db = Spinoff.sqlite(db_path)
      # As Active Record 8.1 writes it.
      db.run(<<~SQL)
        CREATE TABLE "posts" ("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL, "title" varchar NOT NULL, "seen_at" datetime(3), "sent_at" datetime, "created_at" datetime(6) NOT NULL, "updated_at" datetime(6) NOT NULL)
      SQL
      db.close
      model_path = File.join(dir, "post.rb")

      result = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :posts, class_name: "Post",
        path: model_path, superclass: "Record", require_line: nil
      )
      assert result.ok?, result.errors.inspect
      assert_empty result.warnings
      assert_match(/^\s*timestamps$/, result.content)
      assert_match(/^\s*column :seen_at, :datetime$/, result.content)
      assert_match(/^\s*column :sent_at, :datetime$/, result.content)
      refute_includes result.content, ":text"

      check = Spinoff::ModelEmitter.check_files([model_path], db_or_path: db_path)
      assert check.ok?, check.problems.inspect
    end
  end

  def test_check_mode_is_readonly_and_detects_missing_db_missing_table_and_all_drift_types
    with_tmp_db do |dir, db_path|
      # 1. Missing database fails without creating the file
      missing_db = File.join(dir, "missing.sqlite3")
      err = assert_raises(Spinoff::ModelEmitter::MissingDatabaseError) do
        Spinoff::ModelEmitter.check_files([File.join(dir, "article.rb")], db_or_path: missing_db, migrate_command: "road db migrate")
      end
      assert_includes err.message, "road db migrate"
      refute File.exist?(missing_db), "check mode must never create a missing database"

      # 2. Missing table names the migration command
      db = Spinoff.sqlite(db_path)
      db.run("CREATE TABLE other (id INTEGER PRIMARY KEY)")
      db.close
      model_path = File.join(dir, "article.rb")
      File.write(model_path, "class Article < Record\n  table :articles\n  column :id, :integer\nend\n")
      missing_tbl = Spinoff::ModelEmitter.check_files([model_path], db_or_path: db_path, migrate_command: "road db migrate")
      refute missing_tbl.ok?
      assert missing_tbl.problems.any? { |p| p.include?("no table articles") && p.include?("road db migrate") }

      # 3. Clean schema passes on a strictly read-only database file without modifying model file
      File.delete(db_path)
      migrate_sample_schema(db_path)
      Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, superclass: "Record", require_line: nil,
        type_overrides: { tags: :json }
      )
      original_content = File.read(model_path)
      File.chmod(0o444, db_path)
      begin
        clean = Spinoff::ModelEmitter.check_files([model_path], db_or_path: db_path)
        assert clean.ok?, clean.problems.inspect
        assert_equal ["articles"], clean.checked_tables
      ensure
        File.chmod(0o644, db_path)
      end

      # 4. Added, dropped, nullability-changed, type-changed, and default-changed columns
      db = Spinoff.sqlite(db_path)
      db.run("ALTER TABLE articles ADD COLUMN extra TEXT")
      db.run("ALTER TABLE articles DROP COLUMN summary")
      db.run(<<~SQL)
        CREATE TABLE articles_v2 (
          id INTEGER PRIMARY KEY,
          title INTEGER NOT NULL,
          body TEXT,
          views INTEGER NOT NULL DEFAULT (9),
          rating REAL DEFAULT (4.5),
          published BOOLEAN NOT NULL DEFAULT (0),
          published_on INTEGER,
          created_at TIMESTAMP NOT NULL,
          updated_at TIMESTAMP NOT NULL,
          tags TEXT,
          extra TEXT
        );
        DROP TABLE articles;
        ALTER TABLE articles_v2 RENAME TO articles;
      SQL
      db.close

      drift = Spinoff::ModelEmitter.check_files([model_path], db_or_path: db_path)
      refute drift.ok?
      assert_equal original_content, File.read(model_path), "check mode must never modify model files"
      joined = drift.problems.join("\n")
      assert_includes joined, "articles.extra has no column in the class"
      assert_includes joined, "articles has no column summary"
      assert_includes joined, "articles.body may be null"
      assert_includes joined, "articles.title has SQLite type \"INTEGER\""
      assert_includes joined, "articles.published_on has SQLite type \"INTEGER\""
      assert_includes joined, "articles.views has default 9, class declares 0"
    end
  end

  def test_check_models_reuses_spinoff_model_problems_and_checks_types
    with_tmp_db do |_dir, db_path|
      db = Spinoff.sqlite(db_path)
      db.run("CREATE TABLE widgets (id INTEGER PRIMARY KEY, name VARCHAR(50) NOT NULL, count INTEGER NOT NULL DEFAULT 1)")
      db.close

      mod = Module.new
      read_db = Spinoff.sqlite(db_path, readonly: true)
      mod.define_singleton_method(:db) { read_db }
      klass = Class.new(Spinoff::Model) do
        define_singleton_method(:name) { "WidgetCheck" }
        define_singleton_method(:db) { mod.db }
        table :widgets
        column :id, :integer
        column :name, :string, null: false, limit: 50
        column :count, :integer, null: false, default: 1
      end

      begin
        ok = Spinoff::ModelEmitter.check_models([klass], db_or_path: db_path)
        assert ok.ok?, ok.problems.inspect

        # Mutate schema: change count type to TEXT and drop limit match
        read_db.close
        wdb = Spinoff.sqlite(db_path)
        wdb.run("DROP TABLE widgets; CREATE TABLE widgets (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL, count TEXT NOT NULL)")
        wdb.close

        bad = Spinoff::ModelEmitter.check_models([klass], db_or_path: db_path)
        refute bad.ok?
        joined = bad.problems.join("\n")
        assert_includes joined, "widgets.count has SQLite type \"TEXT\""
        assert_includes joined, "widgets.name has limit 20, class declares limit 50"
      ensure
        Spinoff::Model.subclasses_seen.delete(klass)
        begin
          read_db.close
        rescue StandardError
          nil
        end
      end
    end
  end

  def test_generated_model_reads_and_writes_on_cruby_and_native_ffi_when_spinel_root_set
    with_tmp_db do |dir, db_path|
      migrate_sample_schema(db_path)
      model_path = File.join(dir, "article.rb")

      res = Spinoff::ModelEmitter.emit(
        db_or_path: db_path, table: :articles, class_name: "Article",
        path: model_path, superclass: "AppRecord", require_line: nil,
        type_overrides: { tags: :json }
      )
      assert res.ok?, res.errors.inspect

      driver = File.join(dir, "driver.rb")
      spinoff_lib = File.expand_path("../lib", __dir__)
      File.write(driver, <<~RUBY)
        require "spinoff/model"

        DB_PATH = ARGV[0]
        DB = Spinoff.sqlite(DB_PATH)

        class AppRecord < Spinoff::Model
          def self.db = DB
        end

        require_relative "article"

        a = Article.create(
          title: "Hello",
          body: "Body text",
          published_on: Date.iso8601("2026-12-15"),
          tags: ["ruby", "spinel"]
        )
        a.update(published: true, views: 7)
        reloaded = Article[a.id]
        puts "id=\#{reloaded.id} title=\#{reloaded.title} views=\#{reloaded.views} published=\#{reloaded.published} date=\#{reloaded.published_on.iso8601} tags=\#{reloaded.tags.join(",")}"
        puts "problems=\#{Spinoff::Model.problems.length}"
        DB.close
      RUBY

      cruby_db = File.join(dir, "cruby.sqlite3")
      FileUtils.cp(db_path, cruby_db)
      cruby_out, cruby_err, cruby_st = Open3.capture3("ruby", "-I", spinoff_lib, driver, cruby_db)
      assert cruby_st.success?, "CRuby driver failed: #{cruby_err}"
      assert_equal "id=1 title=Hello views=7 published=true date=2026-12-15 tags=ruby,spinel\nproblems=0\n", cruby_out

      spinel_root = ENV["SPINEL_ROOT"]
      if spinel_root && File.executable?(File.join(spinel_root, "bin", "spinel"))
        native_bin = File.join(dir, "driver")
        _cout, cerr, cst = Open3.capture3(
          File.join(spinel_root, "bin", "spinel"), "--strict-require", "-I", spinoff_lib, driver, "-o", native_bin
        )
        assert cst.success?, "Spinel native FFI compile failed:\n#{cerr}"

        native_db = File.join(dir, "native.sqlite3")
        FileUtils.cp(db_path, native_db)
        native_out, native_err, native_st = Open3.capture3(native_bin, native_db)
        assert native_st.success?, "Native driver failed: #{native_err}"
        assert_equal cruby_out, native_out
      end
    end
  end
end
