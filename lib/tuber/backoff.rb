# frozen_string_literal: true

class Tuber
  # The waits between the connect attempts of a command that waits for the
  # server (see Tuber::Configuration#wait_for_server): each twice the last.
  #
  # A restart takes seconds, so the first are short, and work starts again soon
  # after it. MAX keeps an outage of hours from being noticed late: a job
  # reserved over a restart of tuber is kept for at least 30 seconds once it's
  # back, which a worker has to be in time for.
  #
  # @api private
  class Backoff
    # Longest wait, in seconds, unless the first is longer.
    MAX = 10

    # Shortest, for a connect_retry_interval of 0: these don't run out of tries.
    MIN = 0.1

    # @param [Numeric] first Seconds to wait the first time
    # @param [Numeric] limit Seconds to go on for, Float::INFINITY for ever
    def initialize(first, limit)
      @wait = [first, MIN].max
      @max = [@wait, MAX].max
      @ends = now + limit
    end

    # @return [Numeric, nil] Seconds to wait before the next attempt, or nil
    #   once the time is up. The last wait ends as it is.
    def next
      left = @ends - now
      return if left <= 0

      wait = [@wait, left].min
      @wait = [@wait * 2, @max].min
      wait
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
