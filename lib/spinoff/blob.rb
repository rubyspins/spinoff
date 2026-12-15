# frozen_string_literal: true

module Spinoff
  # Explicit binary value so a binary-encoded HTTP String still binds as TEXT.
  class Blob
    attr_reader :bytes

    def initialize(bytes)
      @bytes = bytes.b
    end
  end

  def self.blob(bytes) = Blob.new(bytes)
end
