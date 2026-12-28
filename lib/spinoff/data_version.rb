# frozen_string_literal: true

# The data version of a database, for a cache to check: an Integer that changes when another
# connection commits, from this process or another. Opt-in: require "spinoff/data_version".
#
#   DATA = Spinoff::DataVersion.new { Spinoff.postgres(url) }       # or Spinoff.sqlite(path, readonly: true)
#   DATA.version                                                    # equal while nothing was committed
#
# It asks on a connection of its own, one per process, which its threads share. The block opens
# it on the first call in each. With SQLite, make that call after forking: a native child cannot
# use a WAL database whose connection it inherited (docs/concurrency.md).
require_relative "../spinoff"

module Spinoff
  class DataVersion
    def initialize(&connect)
      raise ArgumentError, "DataVersion needs a block that opens a connection" if connect.nil?

      @connect = connect
      @lock = Mutex.new
      @db = nil
      @pid = 0
    end

    def version
      @lock.synchronize do
        if @pid != Process.pid
          @inherited = @db # the parent's: closing or collecting it here would end the parent's session
          @db = @connect.call
          @pid = Process.pid
        end
        @db.data_version
      end
    end
  end
end
