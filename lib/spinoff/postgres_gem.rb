# frozen_string_literal: true

# CRuby driver wrapping the pg gem. lib/spinoff/postgres.rb requires it; nothing else should.
require "pg"

module Spinoff
  class Postgres
    def self.translate_pg_error(error, conn = nil)
      res = error.respond_to?(:result) ? error.result : nil
      sqlstate = res ? res.result_error_field(PG::PG_DIAG_SQLSTATE).to_s : ""
      msg = res ? res.result_error_field(PG::PG_DIAG_MESSAGE_PRIMARY).to_s : ""
      msg = error.message if msg.empty?
      is_bad = error.is_a?(PG::ConnectionBad) || error.is_a?(PG::UnableToSend) ||
               (conn && (conn.finished? || conn.status != PG::CONNECTION_OK))
      PostgresError.for(sqlstate, msg, bad_connection: is_bad)
    end

    class Statement
      def initialize(connection, name, sql)
        @connection = connection
        @name = name
        @sql = sql
        @used = false
        @stale = false
        @params = []
        @res = nil
        @row = -1
        @ntuples = 0
        @executed = false
        @closed = false
      end

      def reset
        clear_result
        @params.clear
        @row = -1
        @ntuples = 0
        @executed = false
        self
      end

      def bind_int(i, value) = set_param(i, value.to_s)
      def bind_float(i, value) = set_param(i, value.to_s)
      def bind_bool(i, value) = set_param(i, value ? "t" : "f")

      def bind_text(i, value)
        text = value.encoding == Encoding::BINARY ? value.dup.force_encoding(Encoding::UTF_8) : value
        Postgres.check_text!(text)
        set_param(i, text)
      end

      def bind_blob(i, value) = set_param(i, { value: value.b, format: 1 })
      def bind_null(i) = set_param(i, nil)

      def step
        unless @executed
          @executed = true
          renew if @stale
          begin
            @res = execute
          rescue FeatureNotSupported => e
            # Another connection changed the columns this statement returns. A transaction
            # is aborted by now, so only a statement on its own can run again.
            raise e unless @used
            @stale = true
            raise e if @connection.in_transaction?
            renew
            @res = execute
          end
          @used = true
          @ntuples = @res.ntuples
          @connection.record_changes(@res.cmd_tuples)
          @row = 0
          return @row < @ntuples
        end
        @row += 1
        @row < @ntuples
      end

      def column_count = @res.nil? ? 0 : @res.nfields
      def column_name(i) = @res.fname(i)

      def column_type(i)
        raw = @res.getvalue(@row, i)
        return Postgres::NULL if raw.nil?
        Postgres.column_type_for_oid(@res.ftype(i), raw)
      end

      def int(i) = @res.getvalue(@row, i).to_i
      def float(i) = @res.getvalue(@row, i).to_f
      def bool(i) = @res.getvalue(@row, i) == "t"

      def text(i)
        v = @res.getvalue(@row, i)
        v.nil? ? "" : Postgres.value_text(@res.ftype(i), v.dup.force_encoding(Encoding::UTF_8))
      end

      def blob(i)
        PG::Connection.unescape_bytea(@res.getvalue(@row, i)).b
      end

      def close
        return if @closed
        @closed = true
        clear_result
        @connection.deallocate(@name)
        nil
      end

      private

      def renew
        @connection.deallocate(@name)
        @name = @connection.prepare_name(@sql)
        @stale = false
        @used = false
      end

      def execute
        @connection.raw.exec_prepared(@name, @params)
      rescue PG::Error => e
        raise Postgres.translate_pg_error(e, @connection.raw)
      end

      def clear_result
        if @res
          @res.clear
          @res = nil
        end
      end

      def set_param(i, value)
        raise Spinoff::PostgresError, "bind index out of range: #{i}" if i < 1
        @params[i - 1] = value
        self
      end
    end

    def initialize(conninfo)
      @conninfo = conninfo
      @changes = 0
      @stmt_seq = 0
      @closed = false
      @conn = PG.connect(conninfo)
      exec(SESSION_SQL)
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e)
    end

    def raw = @conn || raise(Spinoff::PostgresError, CLOSED)
    def changes = @changes
    def record_changes(n) = (@changes = n)

    def bad?
      @conn.nil? || @conn.finished? || @conn.status != PG::CONNECTION_OK
    end

    # Non-blocking idle socket check: 0s select costs no network round-trip when healthy,
    # and drains any server-sent FATAL/EOF when the backend terminated while idle.
    def alive?
      return false if bad?
      io = @conn.socket_io
      8.times do
        return true if IO.select([io], nil, nil, 0).nil?
        @conn.consume_input
        return false if @conn.status != PG::CONNECTION_OK
      end
      @conn.status == PG::CONNECTION_OK
    rescue PG::Error, IOError, SystemCallError
      false
    end

    def in_transaction?
      return false if bad?
      tx = @conn.transaction_status
      tx == PG::PQTRANS_INTRANS || tx == PG::PQTRANS_INERROR
    end

    # True after an error inside a transaction, until it is rolled back.
    def aborted? = !bad? && @conn.transaction_status == PG::PQTRANS_INERROR

    def reset!
      raise Spinoff::PostgresError, CLOSED if @closed
      if @conn.nil? || @conn.finished?
        @conn = PG.connect(@conninfo)
      else
        @conn.reset
      end
      @stmt_seq = 0
      @changes = 0
      exec(SESSION_SQL)
      self
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e, @conn)
    end

    def exec(sql)
      res = raw.exec(sql)
      begin
        @changes = res.cmd_tuples
      ensure
        res.clear
      end
      self
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e, @conn)
    end

    def exec_params(sql, binds = [])
      encoded = binds.map { |v| encode_param(v) }
      res = raw.exec_params(sql, encoded)
      begin
        @changes = res.cmd_tuples
        extract_rows(res)
      ensure
        res.clear
      end
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e, @conn)
    end

    def prepare(sql) = Statement.new(self, prepare_name(sql), sql)

    # Prepares sql on the server and returns the name it has there.
    def prepare_name(sql)
      @stmt_seq += 1
      name = "spinoff_s#{@stmt_seq}"
      raw.prepare(name, sql)
      name
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e, @conn)
    end

    def deallocate(name)
      return if bad?
      tx = @conn.transaction_status
      return unless tx == PG::PQTRANS_IDLE || tx == PG::PQTRANS_INTRANS
      res = @conn.exec("DEALLOCATE \"#{name}\"")
      res.clear
      nil
    rescue PG::Error
      nil
    end

    # The next notification on a channel this connection listens on, or nil after timeout
    # seconds (nil waits for ever).
    def wait_for_notification(timeout)
      found = nil
      raw.wait_for_notify(timeout) do |channel, pid, payload|
        found = Notification.new(channel.dup.force_encoding(Encoding::UTF_8), pid, payload.to_s.dup.force_encoding(Encoding::UTF_8))
      end
      found
    rescue PG::Error => e
      raise Postgres.translate_pg_error(e, @conn)
    end

    def close
      @closed = true
      if @conn && !@conn.finished?
        @conn.close
      end
      @conn = nil
      nil
    end

    private

    def encode_param(value)
      case value
      when nil then nil
      when true then "t"
      when false then "f"
      when Integer, Float then value.to_s
      when Time then Postgres.format_time(value)
      when Blob then { value: value.bytes, format: 1 }
      else
        s = value.to_s
        s = s.dup.force_encoding(Encoding::UTF_8) if s.encoding == Encoding::BINARY
        Postgres.check_text!(s)
      end
    end

    def extract_rows(res)
      ntuples = res.ntuples
      nfields = res.nfields
      return [] if ntuples == 0 || nfields == 0
      names = (0...nfields).map { |c| res.fname(c) }
      oids = (0...nfields).map { |c| res.ftype(c) }
      rows = []
      r = 0
      while r < ntuples
        row = {}
        c = 0
        while c < nfields
          row[names[c]] = read_cell(res, r, c, oids[c])
          c += 1
        end
        rows << row
        r += 1
      end
      rows
    end

    def read_cell(res, row, col, oid)
      raw = res.getvalue(row, col)
      return nil if raw.nil?
      case Postgres.column_type_for_oid(oid, raw)
      when INTEGER then raw.to_i
      when FLOAT then raw.to_f
      when BOOL then raw == "t"
      when BLOB then PG::Connection.unescape_bytea(raw).b
      else Postgres.value_text(oid, raw.dup.force_encoding(Encoding::UTF_8))
      end
    end
  end
end
