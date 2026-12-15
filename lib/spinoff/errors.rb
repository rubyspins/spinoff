# frozen_string_literal: true

module Spinoff
  # Base class for database errors raised by any Spinoff driver.
  class Error < StandardError
  end

  class SQLiteError < Error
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

  # PostgreSQL driver error (bad SQL, parameter error, server error).
  class PostgresError < Error
  end

  # PostgreSQL serialization failure (40001) or deadlock detected (40P01).
  # Roll back and retry the whole transaction; Spinoff never retries silently.
  class SerializationFailure < PostgresError
  end

  # The server closed or dropped the connection.
  class ConnectionLost < PostgresError
  end
end
