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
module Spinoff
  class SQLiteError < StandardError
    # The error for SQLite's message: a constraint failure has a class of its own, so an
    # app can rescue "this slug is taken" without reading the text.
    def self.for(message)
      case message
      when /\AUNIQUE constraint failed/ then UniqueConstraintViolation.new(message)
      when /\AFOREIGN KEY constraint failed/ then ForeignKeyConstraintViolation.new(message)
      when /\ANOT NULL constraint failed/ then NotNullConstraintViolation.new(message)
      when /\ACHECK constraint failed/ then CheckConstraintViolation.new(message)
      when /\Adatabase (table )?is locked/ then DatabaseBusy.new(message)
      else new(message)
      end
    end
  end

  # SQLITE_BUSY or SQLITE_LOCKED ("database is locked"): another connection holds the lock
  # past the busy timeout, or this transaction read a snapshot another process has since
  # written past. Roll back and retry the whole transaction; never retry one statement.
  class DatabaseBusy < SQLiteError
  end

  class ConstraintViolation < SQLiteError
  end

  class UniqueConstraintViolation < ConstraintViolation
  end

  class ForeignKeyConstraintViolation < ConstraintViolation
  end

  class NotNullConstraintViolation < ConstraintViolation
  end

  class CheckConstraintViolation < ConstraintViolation
  end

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
      ffi_source <<~C
        #include <sqlite3.h>
        /* Handles cross into Ruby as integers: 0 is "none". */
        long spinoff_db_open(const char *path, int readonly) {
          sqlite3 *db = NULL;
          int mode = readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
          int rc = sqlite3_open_v2(path, &db, mode | SQLITE_OPEN_NOMUTEX, NULL);
          if (rc != SQLITE_OK) { sqlite3_close(db); return 0; }
          return (long)(intptr_t)db;
        }
        int spinoff_db_exec(long db, const char *sql) { return sqlite3_exec((sqlite3 *)(intptr_t)db, sql, NULL, NULL, NULL); }
        const char *spinoff_db_errmsg(long db) { return db ? sqlite3_errmsg((sqlite3 *)(intptr_t)db) : "cannot open database"; }
        long spinoff_db_last_id(long db) { return (long)sqlite3_last_insert_rowid((sqlite3 *)(intptr_t)db); }
        int spinoff_db_changes(long db) { return sqlite3_changes((sqlite3 *)(intptr_t)db); }
        int spinoff_db_close(long db) { return sqlite3_close_v2((sqlite3 *)(intptr_t)db); }
        long spinoff_st_prepare(long db, const char *sql) {
          sqlite3_stmt *st = NULL;
          if (sqlite3_prepare_v3((sqlite3 *)(intptr_t)db, sql, -1, SQLITE_PREPARE_PERSISTENT, &st, NULL) != SQLITE_OK) return 0;
          return (long)(intptr_t)st;
        }
        int spinoff_st_reset(long st) {
          sqlite3_stmt *s = (sqlite3_stmt *)(intptr_t)st;
          sqlite3_clear_bindings(s);
          return sqlite3_reset(s);
        }
        int spinoff_st_bind_int(long st, int i, long v) { return sqlite3_bind_int64((sqlite3_stmt *)(intptr_t)st, i, (sqlite3_int64)v); }
        int spinoff_st_bind_text(long st, int i, const char *s, long len) {
          return sqlite3_bind_text((sqlite3_stmt *)(intptr_t)st, i, s, (int)len, SQLITE_TRANSIENT);
        }
        int spinoff_st_bind_blob(long st, int i, const char *s, long len) {
          if (len == 0) return sqlite3_bind_zeroblob((sqlite3_stmt *)(intptr_t)st, i, 0);
          return sqlite3_bind_blob64((sqlite3_stmt *)(intptr_t)st, i, s, (sqlite3_uint64)len, SQLITE_TRANSIENT);
        }
        /* 1 row ready, 0 done, -1 error (the database's errmsg says why). */
        int spinoff_st_step(long st) {
          int rc = sqlite3_step((sqlite3_stmt *)(intptr_t)st);
          return rc == SQLITE_ROW ? 1 : rc == SQLITE_DONE ? 0 : -1;
        }
        long spinoff_st_int(long st, int i) { return (long)sqlite3_column_int64((sqlite3_stmt *)(intptr_t)st, i); }
        const char *spinoff_st_text(long st, int i) {
          sqlite3_stmt *s = (sqlite3_stmt *)(intptr_t)st;
          const unsigned char *t = sqlite3_column_text(s, i);
          sp_ffi_bin_len = sqlite3_column_bytes(s, i);
          return t ? (const char *)t : "";
        }
        const char *spinoff_st_blob(long st, int i) {
          sqlite3_stmt *s = (sqlite3_stmt *)(intptr_t)st;
          const void *bytes = sqlite3_column_blob(s, i);
          sp_ffi_bin_len = sqlite3_column_bytes(s, i);
          return bytes ? (const char *)bytes : "";
        }
        double spinoff_st_float(long st, int i) { return sqlite3_column_double((sqlite3_stmt *)(intptr_t)st, i); }
        int spinoff_st_type(long st, int i) { return sqlite3_column_type((sqlite3_stmt *)(intptr_t)st, i); }
        int spinoff_st_count(long st) { return sqlite3_column_count((sqlite3_stmt *)(intptr_t)st); }
        const char *spinoff_st_name(long st, int i) {
          const char *n = sqlite3_column_name((sqlite3_stmt *)(intptr_t)st, i);
          return n ? n : "";
        }
        int spinoff_st_bind_float(long st, int i, double v) { return sqlite3_bind_double((sqlite3_stmt *)(intptr_t)st, i, v); }
        int spinoff_st_bind_null(long st, int i) { return sqlite3_bind_null((sqlite3_stmt *)(intptr_t)st, i); }
        int spinoff_st_finalize(long st) { return sqlite3_finalize((sqlite3_stmt *)(intptr_t)st); }
      C
      ffi_func :spinoff_db_open, [:str, :int], :long
      ffi_func :spinoff_db_exec, [:long, :str], :int
      ffi_func :spinoff_db_errmsg, [:long], :str
      ffi_func :spinoff_db_last_id, [:long], :long
      ffi_func :spinoff_db_changes, [:long], :int
      ffi_func :spinoff_db_close, [:long], :int
      ffi_func :spinoff_st_prepare, [:long, :str], :long
      ffi_func :spinoff_st_reset, [:long], :int
      ffi_func :spinoff_st_bind_int, [:long, :int, :long], :int
      ffi_func :spinoff_st_bind_text, [:long, :int, :binstr, :long], :int
      ffi_func :spinoff_st_bind_blob, [:long, :int, :binstr, :long], :int
      ffi_func :spinoff_st_blob, [:long, :int], :binstr
      ffi_func :spinoff_st_step, [:long], :int
      ffi_func :spinoff_st_int, [:long, :int], :long
      ffi_func :spinoff_st_text, [:long, :int], :binstr
      ffi_func :spinoff_st_float, [:long, :int], :double
      ffi_func :spinoff_st_type, [:long, :int], :int
      ffi_func :spinoff_st_count, [:long], :int
      ffi_func :spinoff_st_name, [:long, :int], :str
      ffi_func :spinoff_st_bind_float, [:long, :int, :double], :int
      ffi_func :spinoff_st_bind_null, [:long, :int], :int
      ffi_func :spinoff_st_finalize, [:long], :int
    end

    module Spinoff
      class SQLite
        class Statement
          def initialize(db, st)
            @db = db
            @st = st
          end

          def reset
            SpinoffSQL.spinoff_st_reset(@st)
            self
          end

          def bind_int(i, value)
            bound(SpinoffSQL.spinoff_st_bind_int(@st, i, value))
          end

          def bind_text(i, value)
            bound(SpinoffSQL.spinoff_st_bind_text(@st, i, value, value.bytesize))
          end

          def bind_float(i, value)
            bound(SpinoffSQL.spinoff_st_bind_float(@st, i, value))
          end

          def bind_null(i)
            bound(SpinoffSQL.spinoff_st_bind_null(@st, i))
          end

          def bind_blob(i, value)
            bound(SpinoffSQL.spinoff_st_bind_blob(@st, i, value, value.bytesize))
          end

          # A bind SQLite refused (an index past the statement's last ?) raises, as the
          # sqlite3 gem's driver does, instead of running the statement without it.
          def bound(rc)
            raise Spinoff::SQLiteError.for(SpinoffSQL.spinoff_db_errmsg(@db)) unless rc.zero?
            self
          end

          def blob(i) = SpinoffSQL.spinoff_st_blob(@st, i).b

          def column_count = SpinoffSQL.spinoff_st_count(@st)
          def column_name(i) = SpinoffSQL.spinoff_st_name(@st, i)
          def column_type(i) = SpinoffSQL.spinoff_st_type(@st, i)
          def float(i) = SpinoffSQL.spinoff_st_float(@st, i)

          def step
            rc = SpinoffSQL.spinoff_st_step(@st)
            raise Spinoff::SQLiteError.for(SpinoffSQL.spinoff_db_errmsg(@db)) if rc < 0
            rc == 1
          end

          def int(i)
            SpinoffSQL.spinoff_st_int(@st, i)
          end

          def text(i)
            SpinoffSQL.spinoff_st_text(@st, i).force_encoding(Encoding::UTF_8)
          end

          def close
            SpinoffSQL.spinoff_st_finalize(@st)
            @st = 0
          end
        end

        def initialize(path, readonly: false)
          @db = SpinoffSQL.spinoff_db_open(path, readonly ? 1 : 0)
          raise Spinoff::SQLiteError, "cannot open #{path}" if @db == 0
        end

        def exec(sql)
          raise Spinoff::SQLiteError.for(SpinoffSQL.spinoff_db_errmsg(@db)) if SpinoffSQL.spinoff_db_exec(@db, sql) != 0
          self
        end

        def prepare(sql)
          st = SpinoffSQL.spinoff_st_prepare(@db, sql)
          raise Spinoff::SQLiteError, SpinoffSQL.spinoff_db_errmsg(@db) if st == 0
          Statement.new(@db, st)
        end

        def last_insert_id
          SpinoffSQL.spinoff_db_last_id(@db)
        end

        def changes
          SpinoffSQL.spinoff_db_changes(@db)
        end

        def close
          SpinoffSQL.spinoff_db_close(@db)
          @db = 0
        end
      end
    end
  end
else
  require_relative "sqlite_gem"
end
