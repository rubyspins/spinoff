# frozen_string_literal: true

# A shorter name for query expressions. Opt-in: require "spinoff/sql".
#
#   items.where((SQL[:price] > 100) & (SQL[:stock] > 0)).order(SQL.desc(:price))
require_relative "../spinoff"

SQL = Spinoff
