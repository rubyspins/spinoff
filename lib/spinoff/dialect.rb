# frozen_string_literal: true

module Spinoff
  # SQL and behavior differences for SQLite. PostgreSQL supplies its own dialect object
  # with the same small method set when spinoff/postgres is required.
  class SQLiteDialect
    def name = "sqlite"
    def error_class = SQLiteError

    # SQLite calls the greatest and least of several values max and min.
    def translate_sql(sql)
      return sql unless sql.include?("GREATEST(") || sql.include?("LEAST(")
      sql.gsub("GREATEST(", "max(").gsub("LEAST(", "min(")
    end

    def literal(value) = Spinoff.literal(value)
    def column_type(type) = Spinoff.column_type(type)
    def primary_key_sql(column) = "#{Spinoff.quote(column)} integer NOT NULL PRIMARY KEY AUTOINCREMENT"
    def default_sql(value) = " DEFAULT (#{literal(value)})"

    # Only SQLite's own collations: one an app defines is missing from every other connection.
    def collation_sql(name)
      sql = name.to_s.upcase
      return sql if ["NOCASE", "RTRIM", "BINARY"].include?(sql)
      raise ArgumentError, "SQLite has no collation #{name.inspect}: use NOCASE, RTRIM or BINARY"
    end

    def begin_sql(immediate, _isolation = nil) = immediate ? "BEGIN IMMEDIATE" : "BEGIN"
    def offset_without_limit_sql = " LIMIT -1"
    def max_bind_variables = 999

    def check_commit!(_db) = nil

    def table_exists?(db, name)
      !db.single_value("SELECT 1 FROM sqlite_master WHERE type IN ('table', 'view') AND name = ?", [name.to_s]).nil?
    end

    def table_columns(db, table)
      db.fetch_all("PRAGMA table_info(#{Spinoff.quote(table)})").map do |row|
        { "name" => row["name"], "pk" => row["pk"] != 0, "notnull" => row["notnull"] != 0 }
      end
    end

    def schema_dump_sql(db)
      rows = db.fetch_all(
        "SELECT sql FROM sqlite_master " \
        "WHERE type IN ('table', 'index') AND sql IS NOT NULL " \
        "AND name NOT LIKE 'sqlite_%' AND name != 'schema_info' " \
        "ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END, name"
      )
      return "" if rows.empty?
      "#{rows.map { |r| r["sql"] }.join(";\n")};\n"
    end

    def schema_tables(db)
      tables = db.fetch_all(
        "SELECT name, sql FROM sqlite_master " \
        "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'schema_info' " \
        "ORDER BY name"
      )
      tables.map do |tbl|
        tname = tbl["name"]
        create_sql = tbl["sql"].to_s
        parts = create_sql.include?("(") ? Spinoff.table_parts(create_sql) : []
        collations = {}
        cols = db.fetch_all("PRAGMA table_info(#{Spinoff.quote(tname)})").map do |c|
          part = parts.find { |sql| Spinoff.defines_column?(sql, c["name"]) }
          collation = part && Spinoff.part_collation(part)&.upcase
          collation = nil if collation == "BINARY" # the default
          collations[c["name"]] = collation || "BINARY"
          {
            "name" => c["name"],
            "type" => c["type"].to_s,
            "notnull" => c["notnull"] != 0,
            "default" => c["dflt_value"],
            "pk" => c["pk"].to_i,
            "autoinc" => c["pk"].to_i == 1 && create_sql.upcase.include?("AUTOINCREMENT"),
            "collation" => collation
          }
        end
        fk_rows = db.fetch_all("PRAGMA foreign_key_list(#{Spinoff.quote(tname)})")
        composite = fk_rows.select { |fk| fk["seq"].to_i > 0 }.map { |fk| fk["id"] }
        fks = fk_rows.reject { |fk| composite.include?(fk["id"]) }.map do |fk|
          {
            "from" => fk["from"],
            "table" => fk["table"],
            "to" => fk["to"],
            "on_delete" => fk["on_delete"]
          }
        end
        indexes = []
        uniques = []
        db.fetch_all("PRAGMA index_list(#{Spinoff.quote(tname)})").each do |idx|
          origin = idx["origin"].to_s
          next if origin == "pk"
          keys = db.fetch_all("PRAGMA index_xinfo(#{Spinoff.quote(idx["name"])})")
                    .select { |r| r["key"].to_i == 1 }
                    .sort_by { |r| r["seqno"].to_i }
          idx_cols = keys.map { |r| r["name"].to_s }
          # A partial, expression or descending index is kept as its own SQL, and so is one with
          # another collation than its column's.
          special = idx["partial"].to_i == 1 ||
                    keys.any? do |r|
                      r["name"].nil? || r["desc"].to_i == 1 || r["coll"].to_s.upcase != collations[r["name"]]
                    end
          next if idx_cols.empty?
          if origin == "u"
            uniques << idx_cols
          elsif origin == "c"
            index_sql = special ? db.single_value("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [idx["name"]]) : nil
            indexes << { "name" => idx["name"], "columns" => idx_cols, "unique" => idx["unique"].to_i != 0, "sql" => index_sql }
          end
        end
        {
          "name" => tname,
          "columns" => cols,
          "foreign_keys" => fks,
          "uniques" => uniques.sort,
          "indexes" => indexes.sort_by { |i| i["name"] }
        }
      end
    end

    # The Array given for a LIST, as the one value it binds.
    def list_value(values) = Spinoff.json_text_of(Spinoff.check_list(values))
    def list_sql(sql) = sql

    # One row of a JsonQuery as a JSON object, and all of them as an array.
    def json_row_sql(columns)
      "json_object(#{columns.map { |name| "'#{name.gsub("'", "''")}', #{Spinoff.quote(name)}" }.join(", ")})"
    end

    def json_rows_sql(columns) = "json_group_array(#{json_row_sql(columns)})"
    def lock_sql(_lock) = ""
    def advisory_lock(_db, _key) = nil
    def data_version(db) = db.single_value("PRAGMA data_version", [])
    def user_version(db) = db.single_value("PRAGMA user_version", []).to_i
    def set_user_version(db, version)
      raise ArgumentError, "user_version is an Integer, not #{version.inspect}" unless version.is_a?(Integer)
      db.run("PRAGMA user_version = #{version}")
    end

    def foreign_keys?(db) = db.single_value("PRAGMA foreign_keys", []) == 1
    def enforce_foreign_keys(db, enforced) = db.run("PRAGMA foreign_keys = #{enforced ? "ON" : "OFF"}")
    def foreign_key_violations(db) = db.fetch_all("PRAGMA foreign_key_check")
    def last_insert_id(db) = db.connection.last_insert_id
    def reset_primary_key_sequence(_db, _table) = nil

    def notify(_db, _channel, _payload) = raise(ArgumentError, "notify needs PostgreSQL")
    def listen(_db, _channels, _timeout, _loop, _block) = raise(ArgumentError, "listen needs PostgreSQL")

    def bind_value(st, index, value)
      case value
      when nil then st.bind_null(index)
      when true then st.bind_int(index, 1)
      when false then st.bind_int(index, 0)
      when Integer then st.bind_int(index, value.to_i)
      when Float then st.bind_float(index, value)
      when Time then st.bind_text(index, Spinoff.timestamp(value))
      when Blob then st.bind_blob(index, value.bytes)
      when Arg then raise ArgumentError, "Spinoff::ARG or LIST has no value here: build the dataset's query and give it one"
      when Hash then st.bind_text(index, Spinoff.json_text_of(value))
      else st.bind_text(index, value.to_s)
      end
      nil
    end

    def read_value(st, index)
      case st.column_type(index)
      when SQLite::INTEGER then st.int(index)
      when SQLite::FLOAT then st.float(index)
      when SQLite::NULL then nil
      when SQLite::BLOB then st.blob(index)
      else st.text(index)
      end
    end

    def insert(db, _table, sql, binds)
      return nil if db.write(sql, binds).zero?
      db.last_insert_id
    end

    def set_column_null(db, table, name, allow_null)
      source = table.to_s
      unless db.single_value("PRAGMA foreign_keys", []) == 0
        raise ArgumentError, "#{source}.#{name}: changing null rebuilds the table; do it in a migration"
      end
      old = db[:sqlite_master].where(type: "table", name: source).get(:sql) || raise(ArgumentError, "no table #{source}")
      found = false
      parts = Spinoff.table_parts(old).map do |part|
        next part unless Spinoff.defines_column?(part, name)
        found = true
        plain = part.sub(/ NOT NULL\b/i, "").sub(/(?<!DEFAULT) NULL\b/i, "")
        allow_null ? plain : "#{plain} NOT NULL"
      end
      raise ArgumentError, "no column #{source}.#{name}" unless found
      rebuild_table(db, source, parts)
    end

    def migrate(db, pending, backup:)
      Migrator.back_up(db, backup) if backup
      Migrator.create_schema_info(db)
      enforced = db.single_value("PRAGMA foreign_keys", []) == 1
      db.run("PRAGMA foreign_keys = OFF") if enforced
      version = 0
      pending.each do |migration|
        begin
          # Immediate, and the version read again inside: another process running the same
          # migrations waits here, then skips what the first one committed.
          db.transaction(immediate: true) do
            version = Migrator.current(db)
            if migration.version > version
              migration.apply(Schema.new(db))
              Migrator.check_references(db, migration) if enforced
              db[:schema_info].update(version: migration.version)
            end
          end
        rescue StandardError => e
          raise e unless backup
          raise MigrationError, "migration #{migration.version} failed: #{e.message} (#{e.class}); " \
                                "the database is at migration #{Migrator.current(db)}, and its copy from before migrating is #{backup}"
        end
        version = migration.version if migration.version > version
      end
      version
    ensure
      db.run("PRAGMA foreign_keys = ON") if enforced
    end

    def migrate_down(db, steps, backup:)
      Migrator.back_up(db, backup) if backup
      Migrator.create_schema_info(db)
      enforced = db.single_value("PRAGMA foreign_keys", []) == 1
      db.run("PRAGMA foreign_keys = OFF") if enforced
      version = Migrator.current(db)
      steps.each do |step|
        migration = step[0]
        next_version = step[1]
        begin
          db.transaction(immediate: true) do
            version = Migrator.current(db)
            if version >= migration.version
              migration.revert(Schema.new(db))
              Migrator.check_references(db, migration) if enforced
              db[:schema_info].update(version: next_version)
              version = next_version
            end
          end
        rescue StandardError => e
          raise e unless backup
          raise MigrationError, "migration #{migration.version} down failed: #{e.message} (#{e.class}); " \
                                "the database is at migration #{Migrator.current(db)}, and its copy from before migrating is #{backup}"
        end
      end
      version
    ensure
      db.run("PRAGMA foreign_keys = ON") if enforced
    end

    def check_backup!(_backup) = nil
    def prepare_for_query(_db) = nil
    def after_error(_db, _error) = nil
    def on_ddl(_db) = nil
    def on_run(_db, _sql) = nil
    def needs_rollback?(_db, _depth) = true

    private

    # SQLite's own procedure: a new table, the rows, then the new one in the old one's place.
    def rebuild_table(db, table, parts)
      kept = db[:sqlite_master].where(type: ["index", "trigger"], tbl_name: table).exclude(sql: nil).order(:name).select_map(:sql)
      numbered = db.table_exists?(:sqlite_sequence) ? db[:sqlite_sequence].where(name: table).get(:seq) : nil
      names = db.fetch_all("PRAGMA table_info(#{Spinoff.quote(table)})").map { |row| Spinoff.quote(row["name"]) }
      copy = "#{table}_rebuilt"
      db.run("CREATE TABLE #{Spinoff.quote(copy)} (#{parts.join(", ")})")
      db.run("INSERT INTO #{Spinoff.quote(copy)} (#{names.join(", ")}) SELECT #{names.join(", ")} FROM #{Spinoff.quote(table)}")
      db.run("DROP TABLE #{Spinoff.quote(table)}")
      db.run("ALTER TABLE #{Spinoff.quote(copy)} RENAME TO #{Spinoff.quote(table)}")
      db[:sqlite_sequence].where(name: table).update(seq: numbered) if numbered
      kept.each { |sql| db.run(sql) }
      nil
    end
  end

  def self.sqlite_dialect
    @sqlite_dialect ||= SQLiteDialect.new
  end
end
