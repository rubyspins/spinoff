# The sqlite3 gem's driver: CRuby, and Spinel's bundled sqlite3 package when built with
# -D SPINOFF_BUNDLED_SQLITE. lib/spinoff/sqlite.rb requires it; nothing else should.
require "sqlite3"

module Spinoff
  class SQLite
    # SQLite's own message: the gem appends the SQL text on further lines.
    def self.message(error)
      error.message.lines.first.to_s.chomp.delete_suffix(":")
    end

    class Statement
      def initialize(st)
        @st = st
        @row = nil
      end

      def reset
        @st.reset!
        @st.clear_bindings!
        @row = nil
        self
      end

      def bind_int(i, value) = bind(i, value)

      # Always TEXT, as the native binding is: the sqlite3 gem binds a binary (ASCII-8BIT)
      # String, such as a Rack path segment, as a BLOB, which never equals the same text.
      def bind_text(i, value)
        value = value.dup.force_encoding(Encoding::UTF_8) if value.encoding == Encoding::BINARY
        bind(i, value)
      end

      def bind_float(i, value) = bind(i, value)
      def bind_null(i) = bind(i, nil)
      def bind_blob(i, value) = bind(i, value.b)

      def blob(i) = @row[i].to_s.b

      def column_count = @st.columns.size
      def column_name(i) = @st.columns[i]

      # The type of the value in the current row, as SQLite reports it.
      def column_type(i)
        case @row[i]
        when Integer then INTEGER
        when Float then FLOAT
        when nil then NULL
        else @row[i].encoding == Encoding::BINARY ? BLOB : TEXT
        end
      end

      def float(i)
        @row[i].to_f
      end

      def step
        @row = @st.step
        !@row.nil?
      rescue SQLite3::Exception => e
        raise Spinoff::SQLiteError.for(SQLite.message(e))
      end

      def int(i)
        @row[i].to_i
      end

      def text(i)
        v = @row[i]
        v.nil? ? "" : v.to_s
      end

      def close
        @st.close
      end

      private

      # A refused bind raises Spinoff's error, as the native driver's does.
      def bind(i, value)
        @st.bind_param(i, value)
        self
      rescue SQLite3::Exception => e
        raise Spinoff::SQLiteError.for(SQLite.message(e))
      end
    end

    def initialize(path, readonly: false)
      @db = SQLite3::Database.new(path, readonly: readonly)
    rescue SQLite3::Exception
      raise Spinoff::SQLiteError, "cannot open #{path}"
    end

    def exec(sql)
      @db.execute_batch(sql)
      self
    rescue SQLite3::Exception => e
      raise Spinoff::SQLiteError.for(SQLite.message(e))
    end

    def prepare(sql)
      Statement.new(@db.prepare(sql))
    rescue SQLite3::Exception => e
      raise Spinoff::SQLiteError.for(SQLite.message(e))
    end

    def last_insert_id
      @db.last_insert_row_id
    end

    def changes
      @db.changes
    end

    # Whether a transaction is open, as SQLite sees it.
    def transaction_active? = @db.transaction_active?

    def close
      @db.close
    end
  end
end
