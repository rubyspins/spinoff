# Spinoff::SQLite: the SQLite connection Spinoff datasets run on, one API on both runtimes.
#
#   db = Spinoff::SQLite.new("app.sqlite3")
#   db.exec("PRAGMA journal_mode=WAL")           # statements without rows
#   st = db.prepare("SELECT id, title FROM posts WHERE id = ?")
#   st.reset
#   st.bind_int(1, 42)                           # bind_text(i, str) for text
#   while st.step                                # true while a row is ready
#     st.int(0); st.text(1)                      # typed column reads
#   end
#   db.last_insert_id; db.changes; st.close; db.close
#
# For rows of unknown shape: st.column_count, st.column_name(i) and st.column_type(i)
# (INTEGER, FLOAT, TEXT, BLOB or NULL below), then st.int, st.float or st.text;
# bind_float and bind_null bind the other value kinds.
#
# Reset a statement once you have read what you need (or step it until it returns
# false). A statement left on a row holds a read snapshot: in WAL mode the log cannot
# be checkpointed past it and keeps growing, and once another connection writes, a
# write on this connection fails with "database is locked" whatever the busy timeout.
#
# Native builds call libsqlite3 through Spinel's FFI and a C fragment, so a row
# costs its column Strings and nothing else. The sqlite3 package goes through
# Spinel's emulated C API instead: every value crossing it is a handle that each
# garbage collection walks, and its fork-safety Mutex links the threaded runtime.
# CRuby wraps the sqlite3 gem.
#
# A failing call raises Spinoff::SQLiteError with SQLite's message.
require_relative "errors"

module Spinoff
  class SQLite
    # Column types, as sqlite3_column_type numbers them.
    INTEGER = 1
    FLOAT = 2
    TEXT = 3
    BLOB = 4
    NULL = 5
  end
end

# Spinel selects the driver at build time, so only the chosen one is linked. The two
# conditions are nested on purpose: Spinel folds each of them at build time, but not
# their `&&` once the program also loads the uri package, and it then tried to compile
# both drivers and refused the sqlite3 gem's.
if RUBY_ENGINE == "spinel"
  if defined?(SPINOFF_BUNDLED_SQLITE)
    require_relative "sqlite_gem"
  else
    module SpinoffSQL
      ffi_lib "sqlite3"
      # Only what a declaration can't say: handles SQLite returns through a pointer, and
      # values that come with a length. They cross into Ruby as integers: 0 is "none".
      ffi_source <<~C
        #include <sqlite3.h>
        long spinoff_db_open(const char *path, int readonly) {
          sqlite3 *db = NULL;
          int mode = readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
          int rc = sqlite3_open_v2(path, &db, mode | SQLITE_OPEN_NOMUTEX, NULL);
          if (rc != SQLITE_OK) { sqlite3_close(db); return 0; }
          return (long)(intptr_t)db;
        }
        long spinoff_st_prepare(long db, const char *sql) {
          sqlite3_stmt *st = NULL;
          sqlite3_prepare_v3((sqlite3 *)(intptr_t)db, sql, -1, SQLITE_PREPARE_PERSISTENT, &st, NULL);
          return (long)(intptr_t)st;
        }
        const char *spinoff_st_text(long st, int i) {
          const unsigned char *t = sqlite3_column_text((sqlite3_stmt *)(intptr_t)st, i);
          sp_ffi_bin_len = sqlite3_column_bytes((sqlite3_stmt *)(intptr_t)st, i);
          return t ? (const char *)t : "";
        }
        const char *spinoff_st_blob(long st, int i) {
          const void *bytes = sqlite3_column_blob((sqlite3_stmt *)(intptr_t)st, i);
          sp_ffi_bin_len = sqlite3_column_bytes((sqlite3_stmt *)(intptr_t)st, i);
          return bytes ? (const char *)bytes : "";
        }
      C
      ffi_func :spinoff_db_open, [:str, :int], :long
      ffi_func :spinoff_st_prepare, [:long, :str], :long
      ffi_func :spinoff_st_text, [:long, :int], :binstr
      ffi_func :spinoff_st_blob, [:long, :int], :binstr

      # The rest is SQLite's own functions. :long is a handle, or a 64-bit value.
      ffi_func :sqlite3_exec, [:long, :str, :long, :long, :long], :int, blocking: true
      ffi_func :sqlite3_errmsg, [:long], :str
      ffi_func :sqlite3_last_insert_rowid, [:long], :long
      ffi_func :sqlite3_changes, [:long], :int
      ffi_func :sqlite3_get_autocommit, [:long], :int
      ffi_func :sqlite3_close_v2, [:long], :int
      ffi_func :sqlite3_step, [:long], :int, blocking: true
      ffi_func :sqlite3_reset, [:long], :int
      ffi_func :sqlite3_clear_bindings, [:long], :int
      ffi_func :sqlite3_finalize, [:long], :int
      ffi_func :sqlite3_bind_int64, [:long, :int, :long], :int
      ffi_func :sqlite3_bind_double, [:long, :int, :double], :int
      ffi_func :sqlite3_bind_null, [:long, :int], :int
      ffi_func :sqlite3_bind_zeroblob, [:long, :int, :int], :int
      ffi_func :sqlite3_bind_text, [:long, :int, :binstr, :int, :long], :int
      ffi_func :sqlite3_bind_blob64, [:long, :int, :binstr, :long, :long], :int
      ffi_func :sqlite3_column_count, [:long], :int
      ffi_func :sqlite3_column_name, [:long, :int], :str
      ffi_func :sqlite3_column_type, [:long, :int], :int
      ffi_func :sqlite3_column_int64, [:long, :int], :long
      ffi_func :sqlite3_column_double, [:long, :int], :double

      ROW = 100
      DONE = 101
      TRANSIENT = -1 # SQLite copies the bytes before the call returns

      def self.error(db) = db == 0 ? "cannot open database" : SpinoffSQL.sqlite3_errmsg(db)
    end

    module Spinoff
      class SQLite
        class Statement
          def initialize(db, st)
            @db = db
            @st = st
          end

          def reset
            SpinoffSQL.sqlite3_clear_bindings(@st)
            SpinoffSQL.sqlite3_reset(@st)
            self
          end

          def bind_int(i, value)
            bound(SpinoffSQL.sqlite3_bind_int64(@st, i, value))
          end

          def bind_text(i, value)
            bound(SpinoffSQL.sqlite3_bind_text(@st, i, value, value.bytesize, SpinoffSQL::TRANSIENT))
          end

          def bind_float(i, value)
            bound(SpinoffSQL.sqlite3_bind_double(@st, i, value))
          end

          def bind_null(i)
            bound(SpinoffSQL.sqlite3_bind_null(@st, i))
          end

          def bind_blob(i, value)
            return bound(SpinoffSQL.sqlite3_bind_zeroblob(@st, i, 0)) if value.empty?
            bound(SpinoffSQL.sqlite3_bind_blob64(@st, i, value, value.bytesize, SpinoffSQL::TRANSIENT))
          end

          # A bind SQLite refused (an index past the statement's last ?) raises, as the
          # sqlite3 gem's driver does, instead of running the statement without it.
          def bound(rc)
            raise Spinoff::SQLiteError.for(SpinoffSQL.error(@db)) unless rc.zero?
            self
          end

          def blob(i) = SpinoffSQL.spinoff_st_blob(@st, i).b

          def column_count = SpinoffSQL.sqlite3_column_count(@st)
          def column_name(i) = SpinoffSQL.sqlite3_column_name(@st, i)
          def column_type(i) = SpinoffSQL.sqlite3_column_type(@st, i)
          def float(i) = SpinoffSQL.sqlite3_column_double(@st, i)

          def step
            rc = SpinoffSQL.sqlite3_step(@st)
            raise Spinoff::SQLiteError.for(SpinoffSQL.error(@db)) unless rc == SpinoffSQL::ROW || rc == SpinoffSQL::DONE
            rc == SpinoffSQL::ROW
          end

          def int(i)
            SpinoffSQL.sqlite3_column_int64(@st, i)
          end

          def text(i)
            SpinoffSQL.spinoff_st_text(@st, i).force_encoding(Encoding::UTF_8)
          end

          def close
            SpinoffSQL.sqlite3_finalize(@st)
            @st = 0
          end
        end

        def initialize(path, readonly: false)
          @db = SpinoffSQL.spinoff_db_open(path, readonly ? 1 : 0)
          raise Spinoff::SQLiteError, "cannot open #{path}" if @db == 0
        end

        def exec(sql)
          raise Spinoff::SQLiteError.for(SpinoffSQL.error(@db)) if SpinoffSQL.sqlite3_exec(@db, sql, 0, 0, 0) != 0
          self
        end

        def prepare(sql)
          st = SpinoffSQL.spinoff_st_prepare(@db, sql)
          raise Spinoff::SQLiteError, SpinoffSQL.error(@db) if st == 0
          Statement.new(@db, st)
        end

        def last_insert_id
          SpinoffSQL.sqlite3_last_insert_rowid(@db)
        end

        def changes
          SpinoffSQL.sqlite3_changes(@db)
        end

        # Whether a transaction is open, as SQLite sees it.
        def transaction_active? = SpinoffSQL.sqlite3_get_autocommit(@db).zero?

        def close
          SpinoffSQL.sqlite3_close_v2(@db)
          @db = 0
        end
      end
    end
  end
else
  require_relative "sqlite_gem"
end
