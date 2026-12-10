# frozen_string_literal: true

class Tuber
  # The intervals a Tuber server holds for `rate:` keys (beanstalkd has none):
  # the least time between starts of a key's jobs, across every tube and
  # worker. For a Tuber after 0.23.0.
  #
  # A job says only which rate limit it's under, with put's +rate:+. The
  # server holds what that is, set here, and can be told otherwise at any
  # time, for the jobs already queued too. A key without an interval holds
  # nothing back, so jobs can carry one from the start and be slowed later.
  #
  # The interval runs from the last start of any of the key's jobs, and
  # nothing is saved up while it's idle, so there are no bursts. While the
  # key waits it out, `reserve` hands out other jobs, and a reserve that's
  # waiting takes the key's next job the moment it ends.
  #
  # How many jobs run at once is a `con:` key's business (see Tuber::Cons). A
  # job can have one of each, and the two are separate even with the same
  # name.
  #
  # A tuber with a WAL keeps the intervals over a restart. #default is for
  # one without, which loses them.
  #
  # @example Call an API that allows 2 requests a second, one job per order at a time
  #   tuber.rates.set("shopify", interval: 500)
  #   tube.put order.to_json, rate: "shopify", con: "order-#{order.id}"
  #
  class Rates
    # What a #set left in force: the key's interval (in milliseconds, 0 for
    # none), and whether the set changed it. +applied+ is false when an
    # +if_interval:+ check failed: nothing changed, and +interval+ is the
    # value to retry from.
    SetResult = Struct.new(:interval, :applied) do
      alias_method :applied?, :applied
    end

    # The longest interval tuber takes, a day, in milliseconds.
    MAX_INTERVAL = 86_400_000

    # Default of #set's if_interval:, for no check.
    UNCHECKED = Object.new.freeze
    private_constant :UNCHECKED

    # @!attribute client
    #   @return [Tuber] returns the client instance
    attr_reader :client

    # @param [Tuber] client The tuber client instance.
    def initialize(client)
      @client = client
    end

    # Sets or clears +key+'s interval. It counts from the key's last start,
    # and a shorter one starts a waiting reserve at once.
    #
    # +if_interval:+ makes it a compare-and-set against the interval in
    # force, as #stats and a job's +reserve_stats+ report it: it changes
    # nothing unless that's the one given, +nil+ or 0 meaning none. That way
    # workers that are throttled at once don't each double the interval: each
    # sends the one it saw, and all but the first get +applied?+ false with
    # the one to retry from.
    #
    # A set on a connection that drops is sent again. If the first got
    # through, a set with a check then reports +applied?+ false, with the
    # interval the first one set. Whenever a set reports +applied?+ false
    # with the interval it asked for, the key is where it was meant to be, so
    # a back-off can take it as done.
    #
    # @param [String] key The `rate:` key, as given to put's +rate:+
    # @param [Integer, ActiveSupport::Duration, nil] interval Least time
    #   between the starts of the key's jobs, in milliseconds, from 1 to a
    #   day; nil clears it. A Duration is converted: +2.seconds+ is 2000.
    # @param [Integer, ActiveSupport::Duration, nil] if_interval Change
    #   nothing unless this is the interval in force; nil or 0 for "only if
    #   the key has none"
    # @return [Tuber::Rates::SetResult]
    # @raise [ArgumentError] A value tuber would refuse. Nothing is sent. An
    #   +interval:+ of 0 is one: it could be meant as a pause, and would be
    #   the opposite. (To pause, use Tube#pause, or a `con:` key's limit of 0.)
    # @raise [Tuber::OutOfMemoryError] 10,000 keys already have an interval.
    #   Clearing one always works.
    # @raise [Tuber::UnknownCommandError] The server has no rate-set: it is
    #   beanstalkd, or a tuber up to 0.23.0
    # @example
    #   tuber.rates.set("shopify", interval: 500)
    #   tuber.rates.set("shopify", interval: 2.seconds)
    #   tuber.rates.set("shopify", interval: nil)  # no limit
    #
    #   # On a 429: back off, once however many workers see it
    #   seen = (job.reserve_stats || job.stats).rate_interval
    #   slower = (seen * 2).clamp(1000, Tuber::Rates::MAX_INTERVAL)
    #   tuber.rates.set("shopify", interval: slower, if_interval: seen)
    # @api public
    def set(key, interval:, if_interval: UNCHECKED)
      result(client.connection.transmit(command(Tube.key(:rate, key), interval, if_interval)))
    end

    # Registers +key+'s interval with the connection, which sends it now and
    # again on every new socket: a #set with +if_interval: nil+, so it
    # changes nothing if the key has one. A tuber without a WAL that restarts
    # loses them, and drops every connection, so the reconnect puts this one
    # back before the command that found the connection gone. A value changed
    # by hand stays.
    #
    # Since a key that has an interval keeps it, and a tuber with a WAL keeps
    # it over restarts, changing the value given here changes nothing until
    # the key has none: change a key's interval with #set. A later default
    # for the same key replaces this one on later reconnects.
    #
    # A server that refuses it raises, and the default is forgotten, the one
    # it replaced kept. Refused on a reconnect, as by a server rolled back to
    # one without rate-set, it's skipped with a warning on stderr: the
    # reconnect and the command that made it go on, and the other defaults
    # are still sent.
    #
    # @param [String] key The `rate:` key
    # @param [Integer, ActiveSupport::Duration] interval Least time between
    #   the starts of the key's jobs, in milliseconds, from 1 to a day
    # @return [Tuber::Rates::SetResult] As for #set: +applied?+ false when the
    #   key had an interval already
    # @raise [ArgumentError] A nil interval (a default can't clear one), or a
    #   value tuber would refuse. Nothing is sent or registered.
    # @raise [Tuber::UnknownCommandError] The server has no rate-set
    # @example At boot
    #   tuber.rates.default("shopify", interval: 500)
    # @api public
    def default(key, interval:)
      raise ArgumentError, "a default can't clear an interval: give one" if interval.nil?

      key = Tube.key(:rate, key)
      result(client.connection.transmit_default("rate:#{key}", command(key, interval, nil)))
    end

    # A key's interval and jobs now.
    #
    # Its fields: +key+; +interval+, in milliseconds (0 for none);
    # +interval_left+, how long until it lets another job start (0 if one can
    # now); and +ready+, its ready jobs in any tube.
    #
    # @param [String] key The `rate:` key
    # @return [Tuber::StatStruct, nil] nil for a key with no interval and no
    #   ready jobs
    # @raise [ArgumentError] +key+ isn't a key tuber would take
    # @raise [Tuber::UnknownCommandError] The server is a tuber up to 0.23.0.
    #   From beanstalkd it's Tuber::BadFormatError.
    # @example
    #   stats = tuber.rates.stats("shopify")
    #   stats.interval       # => 500
    #   stats.interval_left  # => 320
    # @api public
    def stats(key)
      StatStruct.from_hash(client.connection.transmit("stats-rate #{Tube.key(:rate, key)}")[:body])
    rescue Tuber::NotFoundError
      nil
    end

    # The keys that have an interval. Keys named only by their jobs aren't
    # listed.
    #
    # @return [Array<String>]
    # @raise [Tuber::UnknownCommandError] The server has no list-rates
    # @example
    #   tuber.rates.list # => ["shopify"]
    # @api public
    def list
      client.connection.transmit('list-rates')[:body]
    end

    # String representation of the rates collection.
    def to_s
      "#<Tuber::Rates>"
    end
    alias :inspect :to_s

    private

    # The rate-set for a #set or #default of +key+, its values checked.
    #
    # @return [String]
    # @raise [ArgumentError]
    def command(key, interval, if_interval)
      milliseconds = value(:interval, interval)
      if milliseconds == '0'
        raise ArgumentError, "invalid interval: 0: give at least 1 millisecond, or nil to clear it. " \
                             "To pause, use Tube#pause or a con: key's limit of 0"
      end

      line = "rate-set #{key} interval=#{milliseconds}"
      line += " if-interval=#{value(:if_interval, if_interval)}" unless if_interval.equal?(UNCHECKED)
      line
    end

    # An interval in milliseconds: a whole number up to MAX_INTERVAL, or nil
    # for `-`. An ActiveSupport::Duration is converted to milliseconds.
    #
    # @return [String]
    # @raise [ArgumentError]
    def value(name, interval)
      return '-' if interval.nil?

      # Only a Duration is in seconds. Not respond_to?(:in_milliseconds):
      # ActiveSupport gives every Numeric that, so plain milliseconds would
      # be multiplied by 1000.
      duration = defined?(ActiveSupport::Duration) && interval.is_a?(ActiveSupport::Duration)
      ms = duration ? interval.to_f * 1000 : interval
      # A Float that is a whole number, give or take what * 1000 adds, as
      # 0.007 * 1000 is 7.000000000000001.
      ms = ms.round if ms.is_a?(Float) && ms.finite? && (ms - ms.round).abs < 1e-6
      text = ms.to_s
      return text if text.match?(/\A\d+\z/) && text.to_i <= MAX_INTERVAL

      raise ArgumentError, "invalid #{name}: #{interval.inspect}: a whole number of milliseconds " \
                           "up to #{MAX_INTERVAL} (a day), or nil"
    end

    # @return [Tuber::Rates::SetResult] What a rate-set's reply says
    def result(res)
      SetResult.new(res[:body]['interval'], res[:status] == 'RATE_SET')
    end
  end
end
