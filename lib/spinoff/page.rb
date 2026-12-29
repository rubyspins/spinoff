# frozen_string_literal: true

module Spinoff
  # One page of a list, made by page(number, per:) on a dataset:
  #   page = items.order(:id).page(2, per: 25)
  #   page.rows       # up to 25 rows, or records from a model
  #   page.next_page  # 3, or nil on the last page
  class Page
    attr_reader :rows, :number, :per

    def self.check(number, per)
      raise ArgumentError, "page takes a whole number from 1, got #{number.inspect}" unless number.is_a?(Integer) && number > 0
      raise ArgumentError, "per must be a whole number from 1, got #{per.inspect}" unless per.is_a?(Integer) && per > 0
    end

    # source is the whole list, for total. found holds one row more than a page when more follow.
    def initialize(source, found, number, per)
      @source = source
      @rows = found.length > per ? found[0, per] : found
      @more = found.length > per
      @number = number
      @per = per
      @total = nil
    end

    def next_page = @more ? @number + 1 : nil
    def previous_page = @number > 1 ? @number - 1 : nil
    def empty? = @rows.empty?

    # The rows in the whole list. The first call counts them with a query of its own.
    def total = @total ||= @source.count

    # The number of the last page, 1 for an empty list. Needs total.
    def last_page = total.zero? ? 1 : (total + @per - 1) / @per
  end
end
