# frozen_string_literal: true

# CRuby-only schema introspector, literal Spinoff::Model declaration emitter, and
# read-only schema drift checker for SQLite databases.
#
# Opt-in: `require "spinoff/model_emitter"`. Never required by `spinoff` or
# `spinoff/model`, so Spinel native builds never compile it.
#
# Shares the column descriptor shape (name, type, null, default, limit) with
# Spinoff::ModelColumn and Road::ResourceField.

require "fileutils"
require "json"
require_relative "../spinoff"
require_relative "model"

module Spinoff
  module ModelEmitter
    MARKER_START = "# spinoff:schema:start"
    MARKER_END = "# spinoff:schema:end"
    STRING_LIMIT = ModelColumn::LIMIT
    DEFAULT_MIGRATE_COMMAND = "ruby server.rb migrate"

    IDENTIFIER = /\A[a-z_][a-z0-9_]*\z/
    RESERVED_COLUMNS = %w[
      db table table_name rows dataset columns errors valid
      save update delete destroy refresh pk to_h set stored new class send
      object_id freeze dup clone
    ].freeze

    class Error < StandardError; end
    class MissingDatabaseError < Error; end
    class MissingTableError < Error; end

    # Shared column descriptor matching Spinoff::ModelColumn and Road::ResourceField.
    ColumnDescriptor = Struct.new(
      :name, :type, :null, :default, :limit,
      :sql_type, :pk, :pk_position, :ambiguous, :ambiguity_reason,
      :unsupported, :unsupported_reason, :raw_default, :default_warning,
      keyword_init: true
    ) do
      def null? = !!null
      def pk? = !!pk
      def ambiguous? = !!ambiguous
      def unsupported? = !!unsupported

      def to_h
        {name: name, type: type, null: !!null, default: default, limit: limit}
      end

      def to_descriptor = to_h

      def column_declaration
        opts = []
        opts << "null: false" unless null
        opts << "default: #{default.inspect}" unless default.nil?
        opts << "limit: #{limit}" if limit && !(type == :string && limit == STRING_LIMIT)
        suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
        "column :#{name}, :#{type}#{suffix}"
      end
    end

    TableSchema = Struct.new(
      :table, :columns, :primary_key, :timestamps, :warnings, :errors, :create_sql,
      keyword_init: true
    ) do
      def valid? = errors.empty?
    end

    EmitResult = Struct.new(
      :table, :class_name, :content, :changed, :wrote, :dry_run,
      :schema, :warnings, :errors,
      keyword_init: true
    ) do
      def ok? = errors.empty?
    end

    CheckResult = Struct.new(
      :ok, :problems, :warnings, :checked_tables,
      keyword_init: true
    ) do
      def ok? = !!ok
    end

    module_function

    # Opens an existing SQLite database strictly read-only. Refuses missing files
    # without creating them, and never migrates or modifies the database.
    def open_readonly(db_path, migrate_command: DEFAULT_MIGRATE_COMMAND)
      if db_path.is_a?(Database)
        return [db_path, false]
      end

      path = db_path.to_s
      if path.empty? || path == ":memory:"
        raise MissingDatabaseError, "explicit SQLite database path is required"
      end
      unless File.file?(path)
        raise MissingDatabaseError,
              "database file not found: #{path} (create and migrate it first with `#{migrate_command}`)"
      end

      [Spinoff.sqlite(path, readonly: true), true]
    end

    # Introspects one SQLite table from an existing Database or read-only file path.
    # `type_overrides` lets callers resolve ambiguous SQLite columns explicitly
    # (e.g. `{ tags: :json }`).
    def introspect(db_or_path, table, type_overrides: {}, migrate_command: DEFAULT_MIGRATE_COMMAND)
      db, owned = open_readonly(db_or_path, migrate_command: migrate_command)
      begin
        table_name = table.to_s
        rows = db.fetch_all("PRAGMA table_info(#{Spinoff.quote(table_name)})")
        if rows.empty?
          raise MissingTableError,
                "no table #{table_name.inspect} in database (run migrations first with `#{migrate_command}`)"
        end

        create_sql = db[:sqlite_master].where(type: "table", name: table_name).get(:sql).to_s
        overrides = normalize_type_overrides(type_overrides)

        warnings = []
        errors = []
        pk_rows = rows.select { |r| r["pk"].to_i > 0 }.sort_by { |r| r["pk"].to_i }
        pk_columns = pk_rows.map { |r| r["name"] }

        if pk_columns.empty?
          errors << "table #{table_name} has no primary key; Spinoff::Model requires a primary key"
        end

        columns = rows.map do |row|
          col = build_column(row, table_name, create_sql, overrides, pk_columns.size)
          warnings << "#{table_name}.#{col.name}: #{col.ambiguity_reason}" if col.ambiguous?
          warnings << "#{table_name}.#{col.name}: #{col.default_warning}" if col.default_warning
          errors << "#{table_name}.#{col.name}: #{col.unsupported_reason}" if col.unsupported?
          if col.pk? && !col.unsupported? && !%i[integer string text].include?(col.type)
            errors << "#{table_name}.#{col.name}: unsupported primary key type :#{col.type} (#{col.sql_type.inspect})"
          end
          col
        end

        by_name = columns.each_with_object({}) { |c, h| h[c.name] = c }
        has_timestamps = by_name["created_at"]&.type == :datetime && by_name["updated_at"]&.type == :datetime

        TableSchema.new(
          table: table_name,
          columns: columns,
          primary_key: pk_columns,
          timestamps: has_timestamps,
          warnings: warnings,
          errors: errors,
          create_sql: create_sql,
        )
      ensure
        db.close if owned
      end
    end

    # Renders just the literal declaration block (table, primary_key, timestamps, columns).
    def render_declarations(schema, indent: "  ", include_markers: true)
      lines = []
      lines << "#{indent}#{MARKER_START}" if include_markers
      lines << "#{indent}table :#{schema.table}"
      if !schema.primary_key.empty? && schema.primary_key != ["id"]
        keys = schema.primary_key.map { |k| ":#{k}" }.join(", ")
        lines << "#{indent}primary_key #{keys}"
      end
      lines << "#{indent}timestamps" if schema.timestamps
      schema.columns.each do |col|
        next if col.unsupported?
        lines << "#{indent}#{col.column_declaration}"
      end
      lines << "#{indent}#{MARKER_END}" if include_markers
      lines.join("\n")
    end

    # Renders a complete compact model file when creating a new file from scratch.
    def render_model(schema, class_name:, superclass: "Spinoff::Model", require_line: 'require "spinoff/model"')
      lines = ["# frozen_string_literal: true", ""]
      lines << require_line << "" if require_line && !require_line.empty?
      lines << "class #{class_name} < #{superclass}"
      lines << render_declarations(schema, indent: "  ", include_markers: true)
      lines << "end"
      lines.join("\n") + "\n"
    end

    # Emits or updates a model file from an explicitly selected SQLite table.
    # Preserves custom validation, associations, hooks, and methods outside the
    # managed schema declaration block. Never modifies files when `dry_run: true`.
    def emit(db_or_path:, table:, class_name:, path: nil, superclass: "Spinoff::Model",
             require_line: 'require "spinoff/model"', type_overrides: {},
             dry_run: false, migrate_command: DEFAULT_MIGRATE_COMMAND)
      existing = path && File.file?(path) ? File.read(path, encoding: "UTF-8") : nil

      # Preserve explicit :json declarations already present in the model file for TEXT columns
      # unless overridden explicitly by the caller.
      inferred_overrides = {}
      if existing
        parse_model_source(existing).each do |decl|
          next unless decl[:table].nil? || decl[:table] == table.to_s
          decl[:columns].each do |col_name, col_info|
            inferred_overrides[col_name] = :json if col_info[:type] == :json
          end
        end
      end
      merged_overrides = inferred_overrides.merge(normalize_type_overrides(type_overrides))

      schema = introspect(db_or_path, table, type_overrides: merged_overrides, migrate_command: migrate_command)
      if !schema.valid?
        return EmitResult.new(
          table: table.to_s, class_name: class_name, content: existing,
          changed: false, wrote: false, dry_run: dry_run,
          schema: schema, warnings: schema.warnings, errors: schema.errors,
        )
      end

      content = if existing
                  merge_into_existing(existing, schema, class_name: class_name)
                else
                  render_model(schema, class_name: class_name, superclass: superclass, require_line: require_line)
                end

      changed = existing != content
      wrote = false
      if path && !dry_run && changed
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
        wrote = true
      end

      EmitResult.new(
        table: table.to_s, class_name: class_name, content: content,
        changed: changed, wrote: wrote, dry_run: dry_run,
        schema: schema, warnings: schema.warnings, errors: [],
      )
    end

    # Checks drift for loaded Spinoff::Model classes against a read-only SQLite database.
    # Reuses `Spinoff::Model.problems` (via `model.schema_problems`) and augments with
    # column type, primary key, limit, and literal default drift checks.
    def check_models(models = nil, db_or_path: nil, migrate_command: DEFAULT_MIGRATE_COMMAND)
      target_models = models || Model.models
      if target_models.empty?
        return CheckResult.new(ok: false, problems: ["no Spinoff::Model classes loaded"], warnings: [], checked_tables: [])
      end

      db = nil
      owned = false
      if db_or_path
        db, owned = open_readonly(db_or_path, migrate_command: migrate_command)
      end

      problems = []
      warnings = []
      checked = []

      begin
        target_models.each do |model|
          table_name = model.table_name
          next if table_name.nil?
          checked << table_name
          conn = db || model.db

          # Reuse Spinoff::Model#schema_problems when inspecting the model's own db;
          # when given an explicit read-only db_or_path, run equivalent checks on `conn`.
          base_problems = if db.nil?
                            model.schema_problems
                          else
                            schema_problems_on(conn, model)
                          end

          if base_problems.any? { |p| p.end_with?(": no table #{table_name}") }
            problems << "#{model.name}: no table #{table_name} (run migrations first with `#{migrate_command}`)"
            next
          end
          problems.concat(base_problems)

          # Detailed introspection checks (types, primary keys, limits, defaults)
          schema = introspect(conn, table_name, migrate_command: migrate_command)
          warnings.concat(schema.warnings)
          problems.concat(schema.errors.map { |e| "#{model.name}: #{e}" })

          by_name = schema.columns.each_with_object({}) { |c, h| h[c.name] = c }

          # Primary key drift
          if !schema.primary_key.empty? && model.key_columns != schema.primary_key
            problems << "#{model.name}: #{table_name} primary key is #{schema.primary_key.join(", ")}, class declares #{model.key_columns.join(", ")}"
          end

          # Per-column type, limit, and literal default drift
          model.columns.each do |col_name, declared|
            actual = by_name[col_name]
            next if actual.nil? || actual.unsupported?
            unless types_compatible?(declared.type, actual)
              problems << "#{model.name}: #{table_name}.#{col_name} has SQLite type #{actual.sql_type.inspect} (:#{actual.type}), class declares :#{declared.type}"
            end
            if declared.type == :string && actual.limit && declared.limit && actual.limit != declared.limit
              problems << "#{model.name}: #{table_name}.#{col_name} has limit #{actual.limit}, class declares limit #{declared.limit}"
            end
            if !actual.default.nil? && declared.default != actual.default
              problems << "#{model.name}: #{table_name}.#{col_name} has default #{actual.default.inspect}, class declares #{declared.default.inspect}"
            end
          end
        end
      ensure
        db.close if owned && db
      end

      CheckResult.new(ok: problems.empty?, problems: problems, warnings: warnings, checked_tables: checked.uniq)
    end

    # Read-only drift check directly against one or more model source files without
    # modifying any file or database.
    def check_files(paths, db_or_path:, migrate_command: DEFAULT_MIGRATE_COMMAND)
      db, owned = open_readonly(db_or_path, migrate_command: migrate_command)
      problems = []
      warnings = []
      checked = []

      begin
        Array(paths).each do |file_path|
          unless File.file?(file_path)
            problems << "model file not found: #{file_path}"
            next
          end
          source = File.read(file_path, encoding: "UTF-8")
          models = parse_model_source(source)
          if models.empty?
            warnings << "#{file_path}: no Spinoff table declarations found"
            next
          end
          models.each do |decl|
            table_name = decl[:table]
            label = decl[:class_name] || file_path
            next unless table_name
            checked << table_name

            begin
              schema = introspect(db, table_name, migrate_command: migrate_command)
            rescue MissingTableError
              problems << "#{label}: no table #{table_name} (run migrations first with `#{migrate_command}`)"
              next
            end

            warnings.concat(schema.warnings)
            problems.concat(schema.errors.map { |e| "#{label}: #{e}" })

            actual_by_name = schema.columns.each_with_object({}) { |c, h| h[c.name] = c }
            declared_cols = decl[:columns]

            # Added columns in DB missing from class
            (actual_by_name.keys - declared_cols.keys).each do |col_name|
              problems << "#{label}: #{table_name}.#{col_name} has no column in the class"
            end

            # Primary key drift
            declared_pk = decl[:primary_key] || ["id"]
            if !schema.primary_key.empty? && declared_pk != schema.primary_key
              problems << "#{label}: #{table_name} primary key is #{schema.primary_key.join(", ")}, class declares #{declared_pk.join(", ")}"
            end

            # Dropped, nullability, type, limit, and default checks
            declared_cols.each do |col_name, col_info|
              actual = actual_by_name[col_name]
              if actual.nil?
                problems << "#{label}: #{table_name} has no column #{col_name}"
                next
              end
              next if actual.unsupported?

              if !actual.pk? && actual.null? != col_info[:null]
                problems << "#{label}: #{table_name}.#{col_name} #{actual.null? ? "may" : "may not"} be null"
              end
              unless types_compatible?(col_info[:type], actual)
                problems << "#{label}: #{table_name}.#{col_name} has SQLite type #{actual.sql_type.inspect} (:#{actual.type}), class declares :#{col_info[:type]}"
              end
              if col_info[:type] == :string && actual.limit
                decl_limit = col_info[:limit] || STRING_LIMIT
                if actual.limit != decl_limit
                  problems << "#{label}: #{table_name}.#{col_name} has limit #{actual.limit}, class declares limit #{decl_limit}"
                end
              end
              if !actual.default.nil? && col_info[:default] != actual.default
                problems << "#{label}: #{table_name}.#{col_name} has default #{actual.default.inspect}, class declares #{col_info[:default].inspect}"
              end
            end
          end
        end
      ensure
        db.close if owned && db
      end

      CheckResult.new(ok: problems.empty?, problems: problems, warnings: warnings, checked_tables: checked.uniq)
    end

    # Parses literal table, primary_key, timestamps, and column declarations from Ruby source.
    def parse_model_source(source)
      models = []
      current = nil

      source.each_line do |raw_line|
        line = raw_line.split("#", 2).first.to_s.strip
        next if line.empty?

        if line.start_with?("class ") && (m = line.match(/\Aclass[ \t]+([A-Z][A-Za-z0-9_:]*)/))
          current = {
            class_name: m[1],
            table: nil,
            primary_key: nil,
            timestamps: false,
            columns: {},
          }
          models << current
          next
        end
        next unless current

        if (m = line.match(/\Atable[ \t]+(?::([a-z0-9_]+)|["']([a-z0-9_]+)["'])\z/))
          current[:table] = m[1] || m[2]
        elsif line.start_with?("primary_key ")
          keys = line.delete_prefix("primary_key").scan(/(?::([a-z0-9_]+)|["']([a-z0-9_]+)["'])/).map { |a, b| a || b }
          current[:primary_key] = keys unless keys.empty?
        elsif line == "timestamps"
          current[:timestamps] = true
        elsif line.start_with?("column ")
          head, after_name = line.delete_prefix("column").split(",", 2)
          next unless head && after_name
          nm = head.strip.match(/\A(?::([a-z0-9_]+)|["']([a-z0-9_]+)["'])\z/)
          next unless nm
          name = nm[1] || nm[2]
          type_tok, rest = after_name.split(",", 2)
          tm = type_tok.to_s.strip.match(/\A:([a-z0-9_]+)\z/)
          next unless tm
          type = tm[1].to_sym
          opts = parse_column_options(rest.to_s)
          current[:columns][name] = {
            name: name,
            type: type,
            null: opts.fetch(:null, true),
            default: opts[:default],
            limit: opts[:limit],
          }
        end
      end

      models.select { |m| m[:table] || !m[:columns].empty? }
    end

    # --- Internal helpers ---

    def normalize_type_overrides(overrides)
      out = {}
      (overrides || {}).each do |k, v|
        sym = v.to_sym
        unless ModelColumn::TYPES.include?(sym)
          raise ArgumentError, "unknown override type :#{sym} for #{k}; supported: #{ModelColumn::TYPES.join(", ")}"
        end
        out[k.to_s] = sym
      end
      out
    end

    def build_column(row, table_name, create_sql, overrides, pk_count)
      name = row["name"].to_s
      sql_type = row["type"].to_s.strip
      notnull = row["notnull"].to_i != 0
      pk_pos = row["pk"].to_i
      is_pk = pk_pos > 0
      raw_default = row["dflt_value"]

      if !IDENTIFIER.match?(name)
        return ColumnDescriptor.new(
          name: name, type: nil, null: !notnull, default: nil, limit: nil,
          sql_type: sql_type, pk: is_pk, pk_position: pk_pos,
          unsupported: true,
          unsupported_reason: "column name #{name.inspect} is not a valid Ruby method identifier",
        )
      end

      if RESERVED_COLUMNS.include?(name)
        return ColumnDescriptor.new(
          name: name, type: nil, null: !notnull, default: nil, limit: nil,
          sql_type: sql_type, pk: is_pk, pk_position: pk_pos,
          unsupported: true,
          unsupported_reason: "column name #{name.inspect} collides with a Spinoff::Model or Object method",
        )
      end

      inferred = classify_sqlite_type(sql_type, name, create_sql, overrides[name])
      if inferred[:unsupported]
        return ColumnDescriptor.new(
          name: name, type: nil, null: !notnull, default: nil, limit: nil,
          sql_type: sql_type, pk: is_pk, pk_position: pk_pos,
          unsupported: true, unsupported_reason: inferred[:reason],
        )
      end

      type = inferred[:type]
      limit = inferred[:limit]
      default_val, default_warning = parse_sqlite_default(raw_default, type)

      # Single integer PK named :id is treated as nullable on unsaved records in Spinoff::Model.
      null_flag = if is_pk && pk_count == 1 && name == "id" && type == :integer
                    true
                  else
                    !notnull && !is_pk
                  end

      ColumnDescriptor.new(
        name: name,
        type: type,
        null: null_flag,
        default: default_val,
        limit: limit,
        sql_type: sql_type,
        pk: is_pk,
        pk_position: pk_pos,
        ambiguous: inferred[:ambiguous] || false,
        ambiguity_reason: inferred[:ambiguity_reason],
        unsupported: false,
        unsupported_reason: nil,
        raw_default: raw_default,
        default_warning: default_warning,
      )
    end

    def classify_sqlite_type(sql_type, col_name, create_sql, override)
      up = sql_type.upcase.strip

      if up == "BLOB"
        return {unsupported: true, reason: "SQLite BLOB column is not supported by Spinoff::Model (use raw Dataset with Spinoff.blob)"}
      end

      if override
        limit = override == :string ? extract_varchar_limit(up) || STRING_LIMIT : nil
        return {type: override, limit: limit, ambiguous: false}
      end

      if up.empty?
        return {
          type: :text, limit: nil, ambiguous: true,
          ambiguity_reason: "untyped SQLite column (no declared type); defaulted to :text — confirm or pass a type override",
        }
      end

      if up.match?(/\A(?:INT|INTEGER|TINYINT|SMALLINT|MEDIUMINT|BIGINT|UNSIGNED BIG INT|INT2|INT8)\b/)
        return {type: :integer, limit: nil, ambiguous: false}
      end

      if (m = up.match(/\A(?:N?VARCHAR|VARYING CHARACTER|N?CHAR|CHARACTER)\s*(?:\((\d+)\))?\z/))
        limit = m[1] ? m[1].to_i : STRING_LIMIT
        return {type: :string, limit: limit, ambiguous: false}
      end

      if up.match?(/\A(?:TEXT|CLOB)\z/)
        # Check if CREATE TABLE explicitly enforces json_valid on this TEXT column.
        if create_sql.match?(/json_valid\s*\(\s*["`]?#{Regexp.escape(col_name)}["`]?\s*\)/i)
          return {
            type: :json, limit: nil, ambiguous: true,
            ambiguity_reason: "SQLite TEXT column has json_valid CHECK; emitted :json (SQLite stores JSON as TEXT)",
          }
        end
        return {type: :text, limit: nil, ambiguous: false}
      end

      if up.match?(/\A(?:DOUBLE PRECISION|DOUBLE|REAL|FLOAT)\z/)
        return {type: :float, limit: nil, ambiguous: false}
      end

      if up.match?(/\A(?:BOOLEAN|BOOL)\z/)
        return {type: :boolean, limit: nil, ambiguous: false}
      end

      if up == "DATE"
        return {type: :date, limit: nil, ambiguous: false}
      end

      if up.match?(/\A(?:TIMESTAMP|DATETIME)(?:\s*\(\d+\))?\z/)
        return {type: :datetime, limit: nil, ambiguous: false}
      end

      if up.match?(/\AJSONB?\z/)
        return {
          type: :json, limit: nil, ambiguous: true,
          ambiguity_reason: "SQLite #{sql_type.inspect} has NUMERIC affinity in SQLite; emitted :json — confirm JSON encoding",
        }
      end

      if up.match?(/\A(?:NUMERIC|DECIMAL)(?:\s*\([^)]+\))?\z/)
        return {
          type: :float, limit: nil, ambiguous: true,
          ambiguity_reason: "ambiguous SQLite #{sql_type.inspect} (NUMERIC affinity); emitted :float — confirm :float vs :integer or :string",
        }
      end

      # SQLite affinity fallback for custom/unknown type names (per SQLite 3.1 type affinity rules)
      affinity_type = if up.include?("INT")
                        :integer
                      elsif up.include?("CHAR") || up.include?("CLOB") || up.include?("TEXT")
                        :text
                      elsif up.include?("REAL") || up.include?("FLOA") || up.include?("DOUB")
                        :float
                      else
                        :text
                      end
      {
        type: affinity_type,
        limit: nil,
        ambiguous: true,
        ambiguity_reason: "ambiguous SQLite type #{sql_type.inspect}; inferred :#{affinity_type} by affinity — confirm or pass a type override",
      }
    end

    def extract_varchar_limit(up)
      m = up.match(/\A(?:N?VARCHAR|VARYING CHARACTER|N?CHAR|CHARACTER)\s*\((\d+)\)\z/)
      m ? m[1].to_i : nil
    end

    def parse_sqlite_default(raw, type)
      return [nil, nil] if raw.nil?

      s = raw.to_s.strip
      # Strip balanced outer parens added by Sequel/Spinoff: DEFAULT (0), DEFAULT ('open')
      while s.start_with?("(") && s.end_with?(")") && balanced_parens?(s[1...-1])
        s = s[1...-1].strip
      end
      return [nil, nil] if s.casecmp("NULL").zero?

      case type
      when :boolean
        return [true, nil] if s == "1" || s.casecmp("true").zero? || s == "'t'" || s == "'true'"
        return [false, nil] if s == "0" || s.casecmp("false").zero? || s == "'f'" || s == "'false'"
      when :integer
        return [s.to_i, nil] if s.match?(/\A-?\d+\z/)
      when :float
        if s.match?(/\A-?\d+\z/)
          return [s.to_i, nil]
        elsif s.match?(/\A-?\d+\.\d+\z/)
          return [nil, "float SQL default #{raw.inspect} omitted from column macro (Spinel compile-time macros accept Integer, Boolean and String literals; SQLite applies the table default)"]
        end
      when :string, :text, :date, :datetime
        if s.start_with?("'") && s.end_with?("'") && s.length >= 2
          return [s[1...-1].gsub("''", "'"), nil]
        end
      when :json
        if s.start_with?("'") && s.end_with?("'") && s.length >= 2
          inner = s[1...-1].gsub("''", "'")
          begin
            JSON.parse(inner)
            return [nil, "JSON SQL default #{raw.inspect} omitted from column macro (Spinel compile-time macros accept scalar literals; SQLite applies the table default)"]
          rescue JSON::ParserError
            return [nil, "default #{raw.inspect} is not valid JSON; omitted from column macro"]
          end
        end
      end

      [nil, "non-literal SQL default #{raw.inspect} omitted from column macro"]
    end

    def balanced_parens?(str)
      depth = 0
      in_quote = false
      str.each_char do |ch|
        if ch == "'"
          in_quote = !in_quote
        elsif !in_quote
          depth += 1 if ch == "("
          depth -= 1 if ch == ")"
          return false if depth < 0
        end
      end
      depth == 0
    end

    def types_compatible?(declared_type, actual_col)
      return true if declared_type == actual_col.type
      up = actual_col.sql_type.to_s.upcase.strip

      case declared_type
      when :string
        up.match?(/\A(?:TEXT|CLOB|N?VARCHAR|VARYING CHARACTER|N?CHAR|CHARACTER)\b/)
      when :text
        up.match?(/\A(?:TEXT|CLOB|N?VARCHAR|VARYING CHARACTER|N?CHAR|CHARACTER)\b/)
      when :json
        up.match?(/\A(?:JSONB?|TEXT|CLOB)\b/)
      when :boolean
        up.match?(/\A(?:BOOL|BOOLEAN|TINYINT|INTEGER|INT)\b/)
      when :date
        up.match?(/\A(?:DATE|TEXT)\z/)
      when :datetime
        up.match?(/\A(?:(?:TIMESTAMP|DATETIME)(?:\s*\(\d+\))?|TEXT)\z/)
      when :float
        up.match?(/\A(?:DOUBLE PRECISION|DOUBLE|REAL|FLOAT|NUMERIC|DECIMAL)\b/)
      else
        false
      end
    end

    def schema_problems_on(conn, model)
      actual = {}
      conn.dialect.table_columns(conn, model.table_name).each { |row| actual[row["name"]] = row }
      return ["#{model.name}: no table #{model.table_name}"] if actual.empty?

      found = (actual.keys - model.columns.keys).map { |column| "#{model.name}: #{model.table_name}.#{column} has no column in the class" }
      model.columns.each do |column, declared|
        row = actual[column]
        if row.nil?
          found << "#{model.name}: #{model.table_name} has no column #{column}"
        elsif !row["pk"] && (!row["notnull"]) != declared.null
          found << "#{model.name}: #{model.table_name}.#{column} #{row["notnull"] ? "may not" : "may"} be null"
        end
      end
      found
    end

    def parse_column_options(rest)
      opts = {}
      if (m = rest.match(/\bnull:\s*(true|false)\b/))
        opts[:null] = (m[1] == "true")
      end
      if (m = rest.match(/\blimit:\s*(\d+)\b/))
        opts[:limit] = m[1].to_i
      end
      if (at = rest.index(/\bdefault:/))
        # Up to the next null: or limit: option, scanned once (no backtracking).
        after = rest[(at + 8)..]
        unless after.empty?
          tail = after.lstrip
          stop = tail.index(/,\s*(?:null|limit):/)
          opts[:default] = parse_ruby_literal((stop ? tail[0, stop] : tail).strip)
        end
      end
      opts
    end

    def parse_ruby_literal(raw)
      return true if raw == "true"
      return false if raw == "false"
      return nil if raw == "nil"
      return raw.to_i if raw.match?(/\A-?\d+\z/)
      return raw.to_f if raw.match?(/\A-?\d+\.\d+\z/)
      if (raw.start_with?('"') && raw.end_with?('"')) || (raw.start_with?("[") && raw.end_with?("]")) || (raw.start_with?("{") && raw.end_with?("}"))
        JSON.parse(raw) rescue raw
      elsif raw.start_with?("'") && raw.end_with?("'")
        raw[1...-1]
      else
        raw
      end
    end

    # Merges regenerated schema declarations into an existing model source file,
    # preserving all custom methods, validations, hooks, and associations.
    def merge_into_existing(source, schema, class_name:)
      lines = source.lines
      # 1. Preferred: replace strictly between managed markers, preserving surrounding indentation.
      start_idx = lines.index { |l| l.strip == MARKER_START }
      end_idx = start_idx ? lines[(start_idx + 1)..].index { |l| l.strip == MARKER_END } : nil
      if start_idx && end_idx
        end_idx += start_idx + 1
        indent = lines[start_idx][/\A[ \t]*/] || "  "
        replacement = render_declarations(schema, indent: indent, include_markers: true) + "\n"
        lines[start_idx..end_idx] = [replacement]
        return lines.join
      end

      # 2. Fallback for an unmarked model file: replace the contiguous table/primary_key/
      #    timestamps/column declaration block inside the target class, leaving everything else intact.
      class_idx = lines.index { |l| l.lstrip.start_with?("class #{class_name}") }
      unless class_idx
        raise Error, "existing file does not define class #{class_name} or #{MARKER_START}..#{MARKER_END} markers"
      end

      class_indent = lines[class_idx][/\A([ \t]*)/, 1]
      body_indent = "#{class_indent}  "

      decl_indices = []
      i = class_idx + 1
      while i < lines.length
        line = lines[i]
        break if line.match?(/\A#{Regexp.escape(class_indent)}end\b/)
        stripped = line.strip
        if stripped.match?(/\A(?:table|primary_key|timestamps|column)\b/)
          decl_indices << i
        end
        i += 1
      end

      rendered = render_declarations(schema, indent: body_indent, include_markers: true) + "\n"
      if decl_indices.empty?
        lines.insert(class_idx + 1, rendered)
      else
        first_i = decl_indices.first
        # Remove all existing table/primary_key/timestamps/column lines while preserving
        # interleaved or trailing associations, validations, hooks, and methods.
        decl_indices.reverse_each { |idx| lines.delete_at(idx) }
        lines.insert(first_i, rendered)
      end

      lines.join
    end
  end
end
