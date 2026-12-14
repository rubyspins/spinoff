# frozen_string_literal: true

# The gem is spin-off; the library is spinoff. Bundler.require loads a gem by its name,
# so this file lets a bare `gem "spin-off"` load Spinoff. Write `require "spinoff"` in
# code, and in a Spinel build, which resolves literal requires to lib/spinoff.rb.
require_relative "spinoff"
