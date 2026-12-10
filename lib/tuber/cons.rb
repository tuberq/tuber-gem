# frozen_string_literal: true

class Tuber
  # Settings a Tuber server holds for a `con:` key (beanstalkd has none), set
  # at runtime rather than on the key's jobs: a limit on how many of its jobs
  # are reserved at once, and an interval, the least time between reserves
  # of its jobs, across every tube and worker. Tuber 0.22.0 and later.
  #
  # A key's limit is its setting if it has one, overriding every job's `:N`
  # (`con: [key, n]`), up or down. Otherwise it's the strictest `:N` among
  # its ready and reserved jobs, 1 if none declares one. A key waiting out its
  # interval is skipped by `reserve` the way a full one is, so the worker gets
  # another job, and a reserve that's waiting takes the key's next job the
  # moment the interval ends.
  #
  # Tuber 0.22.0 and 0.23.0 hold the settings in memory only: a restart, or a
  # replica's promotion, clears them. Later ones keep the limit, with a WAL,
  # and not the interval. #default registers an app's values with the
  # connection, which sends them "only if not set" now and on every
  # reconnect, so they come back when tuber does, without undoing values
  # changed by hand.
  #
  # @example Scrape a site that allows 2 requests a second, 4 at a time
  #   tuber.cons.set("shopify", limit: 4, interval: 500)
  #   # => #<struct Tuber::Cons::SetResult limit=4, interval=500, applied=true>
  #   tube.put url, con: "shopify"
  #
  class Cons
    # What a #set left in force: the key's limit and interval (in
    # milliseconds, 0 for none), and whether the set changed them. +applied+
    # is false when an +if_limit:+ or +if_interval:+ check failed: nothing
    # changed, and +limit+ and +interval+ are the values to retry from.
    SetResult = Struct.new(:limit, :interval, :applied) do
      alias_method :applied?, :applied
    end

    # The longest interval tuber takes, a day, in milliseconds.
    MAX_INTERVAL = 86_400_000

    # Default of #set's keywords: leave that setting, or skip that check.
    KEEP = Object.new.freeze
    private_constant :KEEP

    # @!attribute client
    #   @return [Tuber] returns the client instance
    attr_reader :client

    # @param [Tuber] client The tuber client instance.
    def initialize(client)
      @client = client
    end

    # Sets or clears +key+'s limit and interval. A keyword left out leaves
    # that setting as it is; +nil+ clears it, so the key's jobs' `:N` apply
    # again, or it has no interval. Give at least one of +limit:+ and
    # +interval:+. A raised limit or a shorter interval starts a waiting
    # reserve at once.
    #
    # +if_limit:+ and +if_interval:+ make it a compare-and-set against the
    # values in force, as #stats and a job's +reserve_stats+ report them: it
    # changes nothing unless each is the one given, +nil+ meaning no setting.
    # The checks are all or nothing. That way workers that are throttled at
    # once don't each double the interval: each sends the interval it saw,
    # and all but the first get +applied?+ false with the one to retry from.
    #
    # A set on a connection that drops is sent again. If the first got
    # through, a set with checks then reports +applied?+ false, with the
    # values the first one set. Whenever a set reports +applied?+ false with
    # the values it asked for, the key is where it was meant to be, so a
    # back-off can take it as done.
    #
    # @param [String] key The `con:` key, as given to put's +con:+
    # @param [Integer, nil] limit Most of the key's jobs reserved at once, 0
    #   to start none, or nil to clear
    # @param [Integer, ActiveSupport::Duration, nil] interval Least time
    #   between the starts of the key's jobs, in milliseconds, up to a day;
    #   nil or 0 clears it. A Duration is converted: +2.seconds+ is 2000.
    # @param [Integer, nil] if_limit Change nothing unless this is the limit
    #   in force, 0 for a paused key; nil for "only if the key has no limit
    #   set"
    # @param [Integer, ActiveSupport::Duration, nil] if_interval Change
    #   nothing unless this is the interval in force; nil or 0 for "only if
    #   the key has no interval"
    # @return [Tuber::Cons::SetResult]
    # @raise [ArgumentError] A value tuber would refuse, or neither +limit:+
    #   nor +interval:+. Nothing is sent.
    # @raise [Tuber::OutOfMemoryError] 10,000 keys already have settings.
    #   Clearing one always works.
    # @raise [Tuber::UnknownCommandError] The server has no con-set: it is
    #   beanstalkd, or a tuber older than 0.22.0
    # @example
    #   tuber.cons.set("shopify", limit: 4, interval: 500)
    #   tuber.cons.set("shopify", limit: 0)                   # pause the key
    #   tuber.cons.set("shopify", limit: nil, interval: nil)  # clear both
    #
    #   # Only if the key has no settings
    #   tuber.cons.set("shopify", limit: 4, interval: 500, if_limit: nil, if_interval: nil)
    #
    #   # On a 429: back off, once however many workers see it
    #   seen = (job.reserve_stats || job.stats).concurrency_interval
    #   slower = (seen * 2).clamp(1000, Tuber::Cons::MAX_INTERVAL)
    #   tuber.cons.set("shopify", interval: slower, if_interval: seen)
    # @api public
    def set(key, limit: KEEP, interval: KEEP, if_limit: KEEP, if_interval: KEEP)
      if limit.equal?(KEEP) && interval.equal?(KEEP)
        raise ArgumentError, "con-set needs limit: or interval: (nil clears one)"
      end

      result(client.connection.transmit(command(Tube.key(:con, key), limit, interval, if_limit, if_interval)))
    end

    # Registers +key+'s settings with the connection, which sends them now
    # and again on every new socket: a #set with +if_limit: nil+ for a limit,
    # and another with +if_interval: nil+ for an interval. Each sets its own
    # if the key has none, whatever the other does: a tuber with a WAL after
    # 0.23.0 keeps a key's limit over a restart, and not its interval. A
    # tuber that restarts drops every connection, so the reconnect puts back
    # what the restart cleared, before the command that found the connection
    # gone. A value changed by hand stays.
    #
    # Give a key the same defaults in every process. After a restart the
    # first to reconnect sets them.
    #
    # Since a key keeps a setting it has, changing the value given here
    # changes nothing until the key has none: change a key's settings with
    # #set. A later default for the same key replaces this one on later
    # reconnects.
    #
    # A server that refuses the con-set raises, and the default is
    # forgotten, the one it replaced kept. Refused on a reconnect, as by a
    # server rolled back to one without con-set, it's skipped with a warning
    # on stderr: the reconnect and the command that made it go on, and the
    # other defaults are still sent.
    #
    # @param [String] key The `con:` key
    # @param [Integer] limit Most of the key's jobs reserved at once, 0 to
    #   start none
    # @param [Integer, ActiveSupport::Duration] interval Least time between
    #   the starts of the key's jobs, in milliseconds, from 1 to a day
    # @return [Tuber::Cons::SetResult] The limit and interval now in force,
    #   with +applied?+ false when the key already had one of the settings
    #   given
    # @raise [ArgumentError] Neither +limit:+ nor +interval:+, a nil one or an
    #   interval of 0 (a default can't clear a setting), or a value tuber
    #   would refuse. Nothing is sent or registered.
    # @raise [Tuber::UnknownCommandError] The server has no con-set
    # @example At boot
    #   tuber.cons.default("shopify", limit: 4, interval: 500)
    #   tuber.cons.default("search-api", interval: 2.seconds)
    # @api public
    def default(key, limit: KEEP, interval: KEEP)
      if limit.equal?(KEEP) && interval.equal?(KEEP)
        raise ArgumentError, "a default needs limit: or interval:"
      end
      if limit.nil? || interval.nil? || (!interval.equal?(KEEP) && Cons.interval(:interval, interval) == '0')
        raise ArgumentError, "a default can't clear a setting: give limit: and interval: values, or leave one out"
      end

      key = Tube.key(:con, key)
      # One each, not one for both: an if- check that fails stops the whole
      # con-set, so a limit the server kept would stop the interval.
      commands = []
      commands << command(key, limit, KEEP, nil, KEEP) unless limit.equal?(KEEP)
      commands << command(key, KEEP, interval, KEEP, nil) unless interval.equal?(KEEP)

      connection = client.connection
      previous = connection.add_con_default(key, commands)
      begin
        results = commands.map { |command| result(connection.transmit(command)) }
      rescue Tuber::UnexpectedResponse => ex
        # Only a refusal of one of these: the transmit can first heal the
        # socket, and a refusal of that replay is another command's.
        connection.remove_con_default(key, commands, previous) if commands.include?(ex.cmd)
        raise
      end
      SetResult.new(results.last.limit, results.last.interval, results.all?(&:applied?))
    end

    # A key's settings and jobs now.
    #
    # Its fields: +key+; +limit+, the limit in force, and +limit_set+, true
    # when that is the key's setting, false when it comes from its jobs'
    # `:N`; +interval+, its setting in milliseconds (0 for none), and
    # +interval_left+, how long until it lets another job start (0 if one can
    # now); +running+, its reserved jobs; and +ready+, its ready jobs in any
    # tube.
    #
    # @param [String] key The `con:` key
    # @return [Tuber::StatStruct, nil] nil for a key with no settings and no
    #   ready or reserved jobs
    # @raise [ArgumentError] +key+ isn't a key tuber would take
    # @raise [Tuber::UnknownCommandError] The server is a tuber older than
    #   0.22.0. From beanstalkd it's Tuber::BadFormatError.
    # @example
    #   stats = tuber.cons.stats("shopify")
    #   stats.limit          # => 4
    #   stats.interval_left  # => 320, in milliseconds
    # @api public
    def stats(key)
      StatStruct.from_hash(client.connection.transmit("stats-con #{Tube.key(:con, key)}")[:body])
    rescue Tuber::NotFoundError
      nil
    end

    # The keys that have settings. Keys named only by their jobs aren't
    # listed.
    #
    # @return [Array<String>]
    # @raise [Tuber::UnknownCommandError] The server has no list-cons
    # @example
    #   tuber.cons.list # => ["shopify"]
    # @api public
    def list
      client.connection.transmit('list-cons')[:body]
    end

    # String representation of the cons collection.
    def to_s
      "#<Tuber::Cons>"
    end
    alias :inspect :to_s

    private

    # The con-set for a #set or #default of +key+, its values checked.
    #
    # @return [String]
    # @raise [ArgumentError]
    def command(key, limit, interval, if_limit, if_interval)
      fields = []
      fields << "limit=#{Cons.limit(:limit, limit)}" unless limit.equal?(KEEP)
      fields << "interval=#{Cons.interval(:interval, interval)}" unless interval.equal?(KEEP)
      fields << "if-limit=#{Cons.limit(:if_limit, if_limit)}" unless if_limit.equal?(KEEP)
      fields << "if-interval=#{Cons.interval(:if_interval, if_interval)}" unless if_interval.equal?(KEEP)
      "con-set #{key} #{fields.join(' ')}"
    end

    # @return [Tuber::Cons::SetResult] What a con-set's reply says
    def result(res)
      SetResult.new(res[:body]['limit'], res[:body]['interval'], res[:status] == 'CON_SET')
    end

    public

    # A #set limit: a whole number up to Tube::MAX_NUMBER, or nil for `-`.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.limit(name, value)
      value.nil? ? '-' : Tube.number(name, value)
    end

    # A #set interval in milliseconds: a whole number up to MAX_INTERVAL, or
    # nil for `-`. An ActiveSupport::Duration is converted to milliseconds.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.interval(name, value)
      return '-' if value.nil?

      # Only a Duration is in seconds. Not respond_to?(:in_milliseconds):
      # ActiveSupport gives every Numeric that, so plain milliseconds would
      # be multiplied by 1000.
      ms = defined?(ActiveSupport::Duration) && value.is_a?(ActiveSupport::Duration) ? value.to_f * 1000 : value
      # A Float that is a whole number, give or take what * 1000 adds, as
      # 0.007 * 1000 is 7.000000000000001.
      ms = ms.round if ms.is_a?(Float) && ms.finite? && (ms - ms.round).abs < 1e-6
      text = ms.to_s
      return text if text.match?(/\A\d+\z/) && text.to_i <= MAX_INTERVAL

      raise ArgumentError, "invalid #{name}: #{value.inspect}: a whole number of milliseconds " \
                           "from 0 to #{MAX_INTERVAL} (a day), or nil"
    end
  end
end
