# frozen_string_literal: true

# Schema changes for migrations, shaped like Sequel's schema DSL but with an explicit
# builder: the create_table block receives the table (`|t| t.string :name`) instead of
# running inside it, because Spinel refuses instance_exec. The SQL follows what Sequel
# emits for SQLite (varchar(255) strings, DEFAULT (x), <table>_<columns>_index names), so
# a database first built by Sequel and one built by Spinoff end up with the same schema.
#
#   schema.create_table(:srs_items) do |t|
#     t.primary_key :id
#     t.foreign_key :user_id, :users, null: false, on_delete: :cascade
#     t.string :term_id, null: false
#     t.integer :stage, null: false, default: 0
#     t.unique [:user_id, :term_id]
#     t.index [:user_id, :updated_at]
#   end
module Spinoff
  # The SQL type for a column type name.
  def self.column_type(type)
    return type.sql if type.is_a?(Literal)
    raise ArgumentError, "SQLite has no array columns: use json" if type.is_a?(Array)
    case type
    when :integer then "integer"
    when :string then "varchar(255)"
    when :text then "text"
    when :float then "double precision"
    when :boolean then "boolean"
    when :blob then "blob"
    when :date then "date"
    when :datetime, :timestamptz then "timestamp"
    when :json, :jsonb, :uuid then "text"
    else raise ArgumentError, "unknown column type: #{type}"
    end
  end

  # The column list of an index or constraint: :a or [:a, :b].
  def self.column_list(columns)
    list = columns.is_a?(Array) ? columns : [columns]
    list.map { |c| quote(c) }.join(", ")
  end

  # The columns, constraints and indexes of one CREATE TABLE.
  class TableBuilder
    attr_reader :name, :indexes

    # only_missing: "IF NOT EXISTS" for the table and its indexes.
    def initialize(name, dialect = Spinoff.sqlite_dialect, only_missing: false)
      @name = name
      @dialect = dialect
      @only_missing = only_missing
      @columns = []
      @constraints = []
      @indexes = []
    end

    # primary_key :id is an autoincrementing integer column;
    # primary_key [:user_id, :day] is a composite key over columns defined in the block.
    def primary_key(columns)
      if columns.is_a?(Array)
        @constraints << "PRIMARY KEY (#{Spinoff.column_list(columns)})"
      else
        @columns << @dialect.primary_key_sql(columns)
      end
    end

    def integer(name, null: true, default: nil, unique: false, primary_key: false)
      column(name, :integer, null: null, default: default, unique: unique, primary_key: primary_key)
    end

    # collate: "NOCASE" compares and sorts without regard to the case of ASCII letters; on
    # PostgreSQL it names one of the database's collations.
    def string(name, null: true, default: nil, unique: false, primary_key: false, collate: nil)
      column(name, :string, null: null, default: default, unique: unique, primary_key: primary_key, collate: collate)
    end

    def text(name, null: true, default: nil, unique: false, collate: nil)
      column(name, :text, null: null, default: default, unique: unique, collate: collate)
    end

    def float(name, null: true, default: nil)
      column(name, :float, null: null, default: default)
    end

    def boolean(name, null: true, default: nil)
      column(name, :boolean, null: null, default: default)
    end

    def date(name, null: true, default: nil)
      column(name, :date, null: null, default: default)
    end

    # Holds a Time, written as Spinoff.timestamp; read it back with Spinoff.time.
    def datetime(name, null: true, default: nil)
      column(name, :datetime, null: null, default: default)
    end

    # PostgreSQL's timestamptz, a moment in any zone; datetime on SQLite.
    def timestamptz(name, null: true, default: nil)
      column(name, :timestamptz, null: null, default: default)
    end

    # PostgreSQL's json, jsonb and uuid; text on SQLite.
    def json(name, null: true, default: nil)
      column(name, :json, null: null, default: default)
    end

    def jsonb(name, null: true, default: nil)
      column(name, :jsonb, null: null, default: default)
    end

    #   t.uuid :id, primary_key: true, default: Spinoff.lit("gen_random_uuid()")
    def uuid(name, null: true, default: nil, unique: false, primary_key: false)
      column(name, :uuid, null: null, default: default, unique: unique, primary_key: primary_key)
    end

    # A PostgreSQL array: t.array :tags, :text, null: false, default: [].
    def array(name, type, null: true, default: nil)
      column(name, [type], null: null, default: default)
    end

    # A column of type (:integer, :string, :text, :float, :boolean, :date, :datetime, :blob,
    # :timestamptz, :json, :jsonb or :uuid), or another SQL type: Spinoff.lit("mood").
    def column(name, type, null: true, default: nil, unique: false, primary_key: false, collate: nil)
      @columns << Spinoff.column_sql(name, type, null, default, unique, primary_key, nil, nil, nil, @dialect, collate)
    end

    # A column that references table's primary key, or its column key:.
    def foreign_key(name, table, type: :integer, null: true, on_delete: nil, unique: false, primary_key: false, key: nil,
                    collate: nil)
      @columns << Spinoff.column_sql(name, type, null, nil, unique, primary_key, table, on_delete, key, @dialect, collate)
    end

    def unique(columns)
      @constraints << "UNIQUE (#{Spinoff.column_list(columns)})"
    end

    # A named CHECK over columns: check :votes_value, value: [-1, 1], or check :price, "price > 0".
    def check(name, condition)
      sql = condition.is_a?(String) ? condition : Spinoff.check_sql(condition, @dialect)
      @constraints << "CONSTRAINT #{Spinoff.quote(name)} CHECK (#{sql})"
    end

    # using: names a PostgreSQL index method, as index(:tags, using: :gin).
    def index(columns, unique: false, name: nil, using: nil)
      @indexes << Spinoff.index_sql(@name, columns, unique, name, using, only_missing: @only_missing)
    end

    def create_sql
      "CREATE TABLE #{"IF NOT EXISTS " if @only_missing}#{Spinoff.quote(@name)} (#{(@columns + @constraints).join(", ")})"
    end
  end

  # One column definition, in the order Sequel writes it.
  def self.column_sql(name, type, null, default, unique, primary_key, table, on_delete, key = nil,
                      dialect = Spinoff.sqlite_dialect, collate = nil)
    sql = +"#{quote(name)} #{dialect.column_type(type)}"
    sql << " COLLATE #{dialect.collation_sql(collate)}" unless collate.nil?
    sql << dialect.default_sql(default) unless default.nil?
    sql << " NOT NULL" if !null || primary_key
    sql << " PRIMARY KEY" if primary_key
    sql << " UNIQUE" if unique
    sql << " REFERENCES #{quote(table)}" if table
    sql << "(#{quote(key)})" if table && key
    sql << " ON DELETE #{on_delete.to_s.upcase.tr("_", " ")}" if on_delete
    sql
  end

  # A Hash condition with its values written in, for a CHECK: {status: ["open", "closed"]}.
  def self.check_sql(conditions, dialect = Spinoff.sqlite_dialect)
    parts = conditions.map do |column, value|
      value.is_a?(Array) ? "#{quote(column)} IN (#{value.map { |v| dialect.literal(v) }.join(", ")})" : "#{quote(column)} = #{dialect.literal(value)}"
    end
    parts.join(" AND ")
  end

  # The parts of a CREATE TABLE between its brackets, without comments: its columns, then its constraints.
  def self.table_parts(sql)
    chars = sql[(sql.index("(") + 1)...sql.rindex(")")].chars
    parts = []
    part = +""
    depth = 0
    quoted = nil
    i = 0
    while i < chars.length
      char = chars[i]
      following = chars[i + 1]
      if quoted
        quoted = nil if char == quoted
      elsif char == "-" && following == "-"
        i += 1 while i < chars.length && chars[i] != "\n"
        next
      elsif char == "/" && following == "*"
        i += 2
        i += 1 until i >= chars.length || (chars[i] == "*" && chars[i + 1] == "/")
        i += 2
        part << " "
        next
      elsif ["'", "\"", "`"].include?(char)
        quoted = char
      elsif char == "["
        quoted = "]"
      elsif char == "("
        depth += 1
      elsif char == ")"
        depth -= 1
      elsif char == "," && depth.zero?
        parts << part.strip
        part = +""
        i += 1
        next
      end
      part << char
      i += 1
    end
    parts << part.strip
  end

  # Whether a part of a CREATE TABLE defines this column, however its name is quoted.
  def self.defines_column?(part, name)
    [quote(name), "`#{name}`", "[#{name}]", name.to_s].any? do |written|
      part.start_with?(written) && (part.length == written.length || part[written.length].match?(/\s/))
    end
  end

  # The collation a column's part of a CREATE TABLE names, or nil. SQLite has no pragma for it.
  def self.part_collation(part)
    rest = part.sub(/\A(?:"(?:[^"]|"")*"|`[^`]*`|\[[^\]]*\]|\S+)/, "").gsub(/'(?:[^']|'')*'/, "''")
    inner = ""
    until inner == rest # a CHECK or DEFAULT may have a COLLATE of its own
      inner = rest
      rest = rest.gsub(/\([^()]*\)/, " ")
    end
    rest[/\bCOLLATE\s*["`\[]?(\w+)/i, 1]
  end

  def self.index_sql(table, columns, unique, name, using = nil, only_missing: false)
    list = columns.is_a?(Array) ? columns : [columns]
    index_name = name || default_index_name(table, list)
    method = using ? " USING #{quote(using)}" : ""
    "CREATE #{unique ? "UNIQUE " : ""}INDEX #{"IF NOT EXISTS " if only_missing}#{quote(index_name)} ON #{quote(table)}#{method} (#{column_list(list)})"
  end

  # <table>_<columns>_index, without the schema of a qualified table.
  def self.default_index_name(table, columns)
    "#{column_key(table) || table}_#{columns.map { |c| c.to_s }.join("_")}_index"
  end

  # The schema operations a migration runs, on one Database.
  class Schema
    def initialize(db)
      @db = db
    end

    def [](table) = @db[table]
    def run(sql) = @db.run(sql)

    # Yields a TableBuilder, then creates the table and its indexes.
    def create_table(name)
      table = TableBuilder.new(Spinoff.table_name(name), @db.dialect)
      yield table
      build(table)
    end

    # The same for a table that may be there already: creates what is missing of it and its indexes. A table that is
    # there keeps its columns.
    def create_table?(name)
      table = TableBuilder.new(Spinoff.table_name(name), @db.dialect, only_missing: true)
      yield table
      build(table)
    end

    def drop_table(name)
      @db.run("DROP TABLE #{Spinoff.quote(name)}")
      @db.dialect.on_ddl(@db)
      nil
    end

    def rename_table(from, to)
      @db.run("ALTER TABLE #{Spinoff.quote(from)} RENAME TO #{Spinoff.quote(to)}")
      @db.dialect.on_ddl(@db)
      nil
    end

    def add_column(table, name, type, null: true, default: nil, collate: nil)
      @db.run("ALTER TABLE #{Spinoff.quote(table)} ADD COLUMN " +
              Spinoff.column_sql(name, type, null, default, false, false, nil, nil, nil, @db.dialect, collate))
      @db.dialect.on_ddl(@db)
      nil
    end

    # Adds a column that references other's primary key, or its column key:. SQLite adds one to
    # an existing table only if it may be null.
    def add_foreign_key(table, name, other, type: :integer, on_delete: nil, key: nil)
      @db.run("ALTER TABLE #{Spinoff.quote(table)} ADD COLUMN " +
              Spinoff.column_sql(name, type, true, nil, false, false, other, on_delete, key, @db.dialect))
      @db.dialect.on_ddl(@db)
      nil
    end

    # Lets a column be null, or forbids it. On SQLite, this rebuilds the table with its rows,
    # indexes and triggers (which only a migration may do). On PostgreSQL, it uses ALTER COLUMN.
    def set_column_allow_null(table, name) = @db.dialect.set_column_null(@db, table, name, true)
    def set_column_not_null(table, name) = @db.dialect.set_column_null(@db, table, name, false)

    def drop_column(table, name)
      @db.run("ALTER TABLE #{Spinoff.quote(table)} DROP COLUMN #{Spinoff.quote(name)}")
      @db.dialect.on_ddl(@db)
      nil
    end

    def rename_column(table, from, to)
      @db.run("ALTER TABLE #{Spinoff.quote(table)} RENAME COLUMN #{Spinoff.quote(from)} TO #{Spinoff.quote(to)}")
      @db.dialect.on_ddl(@db)
      nil
    end

    def add_index(table, columns, unique: false, name: nil, using: nil)
      @db.run(Spinoff.index_sql(Spinoff.table_name(table), columns, unique, name, using))
    end

    def drop_index(table, columns, name: nil)
      list = columns.is_a?(Array) ? columns : [columns]
      index = Spinoff.quote(name || Spinoff.default_index_name(table, list))
      # An index is in its table's schema.
      index = table.sql.delete_suffix(Spinoff.quote(Spinoff.column_key(table))) + index if table.is_a?(Identifier)
      @db.run("DROP INDEX #{index}")
    end

    # Executable SQL DDL for all user tables and indexes in this database: SQLite's own
    # statements, or on PostgreSQL what the builder can express (see dump).
    def dump_sql = Schema.dump_sql(@db)

    # Readable Spinoff::Schema Ruby code recreating all user tables and indexes, as one migration
    # numbered like the database's version. It leaves out what the builder cannot express: CHECK
    # constraints, composite foreign keys, string lengths and defaults on foreign key columns.
    def dump = Schema.dump(@db)

    def self.dump_sql(db) = db.dialect.schema_dump_sql(db)

    def self.dump(db)
      tables = by_reference(db.dialect.schema_tables(db))
      version = Migrator.current(db)
      version = 1 if version < 1
      lines = ["# frozen_string_literal: true", "", "Spinoff.migration(#{version}) do |schema|"]
      tables.each_with_index do |tbl, idx|
        lines << "" if idx > 0
        lines << "  schema.create_table(:#{tbl["name"]}) do |t|"
        format_table_body(tbl).each { |line| lines << "    #{line}" }
        lines << "  end"
        tbl["indexes"].each { |index| lines << "  schema.run(#{index["sql"].inspect})" if index["sql"] }
      end
      lines << "end"
      "#{lines.join("\n")}\n"
    end

    # tables with each one after those it references, by name otherwise. PostgreSQL refuses a
    # reference to a table that does not exist yet. Tables that refer to each other keep name order.
    def self.by_reference(tables)
      sorted = []
      placed = {}
      waiting = tables
      until waiting.empty?
        names = waiting.map { |tbl| tbl["name"] }
        ready = waiting.find do |tbl|
          tbl["foreign_keys"].none? { |fk| fk["table"] != tbl["name"] && names.include?(fk["table"]) }
        end
        ready ||= waiting.first
        sorted << ready
        placed[ready["name"]] = true
        waiting = waiting.reject { |tbl| placed[tbl["name"]] }
      end
      sorted
    end

    def self.populate_builder(builder, tbl)
      pks = tbl["columns"].select { |c| c["pk"] > 0 }.sort_by { |c| c["pk"] }
      fk_by_col = {}
      tbl["foreign_keys"].each { |fk| fk_by_col[fk["from"]] = fk }
      tbl["columns"].each do |col|
        cname = col["name"]
        type = map_sql_type(col["type"])
        default_val = parse_default(col["default"], type)
        if pks.length == 1 && col["pk"] == 1 && col["autoinc"]
          builder.primary_key(cname)
        elsif fk_by_col[cname]
          fk = fk_by_col[cname]
          on_del = normalize_on_delete(fk["on_delete"])
          key = fk["to"] && fk["to"] != "id" ? fk["to"] : nil
          builder.foreign_key(cname, fk["table"], type: type, null: !col["notnull"],
                              on_delete: on_del, primary_key: pks.length == 1 && col["pk"] == 1, key: key,
                              collate: col["collation"])
        else
          builder.column(cname, type, null: !col["notnull"], default: default_val,
                         primary_key: pks.length == 1 && col["pk"] == 1, collate: col["collation"])
        end
      end
      builder.primary_key(pks.map { |c| c["name"] }) if pks.length > 1
      tbl["uniques"].each { |ucols| builder.unique(ucols) }
      tbl["indexes"].each do |idx|
        if idx["sql"]
          builder.indexes << idx["sql"]
        else
          builder.index(idx["columns"], unique: idx["unique"], name: idx["name"])
        end
      end
      builder
    end

    def self.format_table_body(tbl)
      lines = []
      pks = tbl["columns"].select { |c| c["pk"] > 0 }.sort_by { |c| c["pk"] }
      fk_by_col = {}
      tbl["foreign_keys"].each { |fk| fk_by_col[fk["from"]] = fk }
      tbl["columns"].each do |col|
        cname = col["name"]
        type = map_sql_type(col["type"])
        default_val = parse_default(col["default"], type)
        if pks.length == 1 && col["pk"] == 1 && col["autoinc"]
          lines << "t.primary_key :#{cname}"
          next
        end
        opts = []
        if fk_by_col[cname]
          fk = fk_by_col[cname]
          opts << "type: :#{type}" unless type == :integer
          opts << "null: false" if col["notnull"]
          on_del = normalize_on_delete(fk["on_delete"])
          opts << "on_delete: :#{on_del}" if on_del
          opts << "primary_key: true" if pks.length == 1 && col["pk"] == 1
          opts << "key: :#{fk["to"]}" if fk["to"] && fk["to"] != "id"
          opts << "collate: #{col["collation"].inspect}" if col["collation"]
          suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
          lines << "t.foreign_key :#{cname}, :#{fk["table"]}#{suffix}"
        else
          opts << "null: false" if col["notnull"]
          if default_val.is_a?(Literal)
            opts << "default: Spinoff.lit(#{default_val.sql.inspect})"
          elsif !default_val.nil?
            opts << "default: #{default_val.inspect}"
          end
          opts << "primary_key: true" if pks.length == 1 && col["pk"] == 1
          opts << "collate: #{col["collation"].inspect}" if col["collation"]
          suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
          if type == :blob || (col["collation"] && type != :string && type != :text)
            lines << "t.column :#{cname}, #{type.inspect}#{suffix}"
          elsif type.is_a?(Array)
            lines << "t.array :#{cname}, :#{type.first}#{suffix}"
          else
            lines << "t.#{type} :#{cname}#{suffix}"
          end
        end
      end
      if pks.length > 1
        lines << "t.primary_key [#{pks.map { |c| ":#{c["name"]}" }.join(", ")}]"
      end
      tbl["uniques"].each do |ucols|
        arg = ucols.length == 1 ? ":#{ucols[0]}" : "[#{ucols.map { |c| ":#{c}" }.join(", ")}]"
        lines << "t.unique #{arg}"
      end
      tbl["indexes"].each do |idx|
        next if idx["sql"]
        cols = idx["columns"]
        arg = cols.length == 1 ? ":#{cols[0]}" : "[#{cols.map { |c| ":#{c}" }.join(", ")}]"
        opts = []
        opts << "unique: true" if idx["unique"]
        default_name = "#{tbl["name"]}_#{cols.join("_")}_index"
        opts << "name: #{idx["name"].inspect}" if idx["name"] != default_name
        suffix = opts.empty? ? "" : ", #{opts.join(", ")}"
        lines << "t.index #{arg}#{suffix}"
      end
      lines
    end

    def self.map_sql_type(raw)
      low = raw.to_s.downcase.strip
      return [map_sql_type(low.delete_suffix("[]"))] if low.end_with?("[]")
      return :timestamptz if low == "timestamp with time zone" || low == "timestamptz"
      return low.to_sym if low == "json" || low == "jsonb" || low == "uuid"
      return :integer if low.start_with?("int", "bigint", "smallint", "tinyint", "mediumint")
      return :string if low.start_with?("varchar", "character varying", "char")
      return :text if low == "text"
      return :float if low.start_with?("double", "real", "float", "numeric", "decimal")
      return :boolean if low.start_with?("bool")
      return :blob if low == "blob" || low == "bytea"
      return :date if low == "date"
      return :datetime if low.start_with?("timestamp", "datetime")
      :text
    end

    def self.parse_default(raw, type)
      return nil if raw.nil?
      s = raw.to_s.strip
      # Strip matching outer parentheses (SQLite writes DEFAULT (0) or DEFAULT ('it''s')).
      while s.length >= 2 && s.start_with?("(") && s.end_with?(")")
        s = s[1..-2].strip
      end
      # Strip PostgreSQL type cast suffix like 'abc'::character varying.
      cast_idx = s.index("::")
      s = s[0...cast_idx].strip if cast_idx && !s.start_with?("'")
      if s.start_with?("'")
        close_q = s.rindex("'")
        if close_q && close_q > 0
          return s[1...close_q].gsub("''", "'")
        end
      end
      return nil if s.casecmp("NULL") == 0
      if type == :boolean
        return true if s == "1" || s.casecmp("TRUE") == 0
        return false if s == "0" || s.casecmp("FALSE") == 0
      end
      return s.to_i if s.match?(/\A-?\d+\z/)
      return s.to_f if s.match?(/\A-?\d+\.\d+\z/)
      Spinoff.lit(raw.to_s.strip) # an expression, such as CURRENT_TIMESTAMP
    end

    def self.normalize_on_delete(action)
      low = action.to_s.upcase.strip
      return nil if low.empty? || low == "NO ACTION"
      low.downcase.tr(" ", "_").to_sym
    end

    private

    def build(table)
      @db.run(table.create_sql)
      table.indexes.each { |sql| @db.run(sql) }
      @db.dialect.on_ddl(@db)
      nil
    end
  end
end
