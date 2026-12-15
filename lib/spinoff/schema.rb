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
    case type
    when :integer then "integer"
    when :string then "varchar(255)"
    when :text then "text"
    when :float then "double precision"
    when :boolean then "boolean"
    when :blob then "blob"
    when :date then "date"
    when :datetime then "timestamp"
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

    def initialize(name, dialect = Spinoff.sqlite_dialect)
      @name = name
      @dialect = dialect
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

    def string(name, null: true, default: nil, unique: false, primary_key: false)
      column(name, :string, null: null, default: default, unique: unique, primary_key: primary_key)
    end

    def text(name, null: true, default: nil, unique: false)
      column(name, :text, null: null, default: default, unique: unique)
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

    # A column of type (:integer, :string, :text, :float, :boolean, :date, :datetime or :blob).
    def column(name, type, null: true, default: nil, unique: false, primary_key: false)
      @columns << Spinoff.column_sql(name, type, null, default, unique, primary_key, nil, nil, nil, @dialect)
    end

    # A column that references table's primary key, or its column key:.
    def foreign_key(name, table, type: :integer, null: true, on_delete: nil, unique: false, primary_key: false, key: nil)
      @columns << Spinoff.column_sql(name, type, null, nil, unique, primary_key, table, on_delete, key, @dialect)
    end

    def unique(columns)
      @constraints << "UNIQUE (#{Spinoff.column_list(columns)})"
    end

    # A named CHECK over columns: check :votes_value, value: [-1, 1], or check :price, "price > 0".
    def check(name, condition)
      sql = condition.is_a?(String) ? condition : Spinoff.check_sql(condition, @dialect)
      @constraints << "CONSTRAINT #{Spinoff.quote(name)} CHECK (#{sql})"
    end

    def index(columns, unique: false, name: nil)
      @indexes << Spinoff.index_sql(@name, columns, unique, name)
    end

    def create_sql
      "CREATE TABLE #{Spinoff.quote(@name)} (#{(@columns + @constraints).join(", ")})"
    end
  end

  # One column definition, in the order Sequel writes it.
  def self.column_sql(name, type, null, default, unique, primary_key, table, on_delete, key = nil,
                      dialect = Spinoff.sqlite_dialect)
    sql = +"#{quote(name)} #{dialect.column_type(type)}"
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

  # The parts of a CREATE TABLE between its brackets: its columns, then its constraints.
  def self.table_parts(sql)
    parts = []
    part = +""
    depth = 0
    quoted = nil
    sql[(sql.index("(") + 1)...sql.rindex(")")].each_char do |char|
      if quoted
        quoted = nil if char == quoted
      elsif ["'", "\"", "`"].include?(char)
        quoted = char
      elsif char == "("
        depth += 1
      elsif char == ")"
        depth -= 1
      elsif char == "," && depth.zero?
        parts << part.strip
        part = +""
        next
      end
      part << char
    end
    parts << part.strip
  end

  def self.index_sql(table, columns, unique, name)
    list = columns.is_a?(Array) ? columns : [columns]
    index_name = name || "#{table}_#{list.map { |c| c.to_s }.join("_")}_index"
    "CREATE #{unique ? "UNIQUE " : ""}INDEX #{quote(index_name)} ON #{quote(table)} (#{column_list(list)})"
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
      table = TableBuilder.new(name.to_s, @db.dialect)
      yield table
      @db.run(table.create_sql)
      table.indexes.each { |sql| @db.run(sql) }
      @db.dialect.on_ddl(@db)
      nil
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

    def add_column(table, name, type, null: true, default: nil)
      @db.run("ALTER TABLE #{Spinoff.quote(table)} ADD COLUMN " +
              Spinoff.column_sql(name, type, null, default, false, false, nil, nil, nil, @db.dialect))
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

    def add_index(table, columns, unique: false, name: nil)
      @db.run(Spinoff.index_sql(table.to_s, columns, unique, name))
    end

    def drop_index(table, columns, name: nil)
      list = columns.is_a?(Array) ? columns : [columns]
      @db.run("DROP INDEX #{Spinoff.quote(name || "#{table}_#{list.map { |c| c.to_s }.join("_")}_index")}")
    end
  end
end
