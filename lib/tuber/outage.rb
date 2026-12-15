# frozen_string_literal: true

class Tuber
  # A time when a worker's connection couldn't reach the server, as given to
  # Tuber::Configuration#on_outage. It starts with the first connect that
  # fails, so a dropped connection that's replaced at once is none.
  class Outage
    # @return [String] The server's address
    attr_reader :address

    # @return [Exception] What the last connect failed with
    attr_reader :error

    # @return [Integer] How many connects have failed
    attr_reader :attempts

    # @param [String] address
    # @param [Float] since When the first connect that failed was begun, on
    #   the monotonic clock
    # @api private
    def initialize(address, since)
      @address = address
      @since = since
      @attempts = 0
    end

    # @return [Float] How long it has lasted, or did
    def seconds
      (@ended || now) - @since
    end

    # @return [Boolean] Whether the server has been reached again
    def over?
      !@ended.nil?
    end

    # @api private
    def failed(error)
      @error = error
      @attempts += 1
    end

    # @api private
    def over!
      @ended = now
    end

    # Whether the app has been told of it, true from the first call with true.
    #
    # @api private
    attr_accessor :reported

    def to_s
      "#<Tuber::Outage address=#{address.inspect} seconds=#{seconds.round(1)} over=#{over?}>"
    end
    alias inspect to_s

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
