# frozen_string_literal: true

class Tuber
  # The limits a Tuber server holds for `con:` keys (beanstalkd has none), set
  # at runtime rather than on the key's jobs: how many of a key's jobs are
  # reserved at once, across every tube and worker. Tuber 0.22.0 and later.
  #
  # A key's limit is the one set here if there is one, overriding every job's
  # `:N` (`con: [key, n]`), up or down. Otherwise it's the strictest `:N`
  # among its ready and reserved jobs, 1 if none declares one.
  #
  # How often jobs start is a `rate:` key's business (see Tuber::Rates).
  #
  # Tuber 0.22.0 and 0.23.0 hold the limits in memory only: a restart, or a
  # replica's promotion, clears them. Later ones keep them, with a WAL.
  # #default registers an app's limit with the connection, which sends it
  # "only if not set" now and on every reconnect, so it comes back when tuber
  # does, without undoing one changed by hand.
  #
  # @example Crawl a site with 4 jobs at a time
  #   tuber.cons.set("shopify", limit: 4)
  #   # => #<struct Tuber::Cons::SetResult limit=4, applied=true>
  #   tube.put url, con: "shopify"
  #
  class Cons
    # What a #set left in force: the key's limit, and whether the set changed
    # it. +applied+ is false when an +if_limit:+ check failed: nothing
    # changed, and +limit+ is the value to retry from.
    SetResult = Struct.new(:limit, :applied) do
      alias_method :applied?, :applied
    end

    # Default of #set's if_limit:, for no check.
    UNCHECKED = Object.new.freeze
    private_constant :UNCHECKED

    # @!attribute client
    #   @return [Tuber] returns the client instance
    attr_reader :client

    # @param [Tuber] client The tuber client instance.
    def initialize(client)
      @client = client
    end

    # Sets or clears +key+'s limit. +nil+ clears it, so the key's jobs' `:N`
    # apply again. A raised limit starts a waiting reserve at once.
    #
    # +if_limit:+ makes it a compare-and-set against the limit in force, as
    # #stats and a job's +reserve_stats+ report it: it changes nothing unless
    # that's the one given, +nil+ meaning none set. So of several workers
    # that change it at once, the first does and the rest get +applied?+
    # false, with the limit to retry from.
    #
    # A set on a connection that drops is sent again. If the first got
    # through, a set with a check then reports +applied?+ false, with the
    # limit the first one set. Whenever a set reports +applied?+ false with
    # the limit it asked for, the key is where it was meant to be, and it can
    # be taken as done.
    #
    # @param [String] key The `con:` key, as given to put's +con:+
    # @param [Integer, nil] limit Most of the key's jobs reserved at once, 0
    #   to start none, or nil to clear
    # @param [Integer, nil] if_limit Change nothing unless this is the limit
    #   in force, 0 for a paused key; nil for "only if the key has no limit
    #   set"
    # @return [Tuber::Cons::SetResult]
    # @raise [ArgumentError] A value tuber would refuse. Nothing is sent.
    # @raise [Tuber::OutOfMemoryError] 10,000 keys already have settings.
    #   Clearing one always works.
    # @raise [Tuber::UnknownCommandError] The server has no con-set: it is
    #   beanstalkd, or a tuber older than 0.22.0
    # @example
    #   tuber.cons.set("shopify", limit: 4)
    #   tuber.cons.set("shopify", limit: 0)    # pause the key
    #   tuber.cons.set("shopify", limit: nil)  # back to its jobs' own
    #   tuber.cons.set("shopify", limit: 8, if_limit: 4)
    # @api public
    def set(key, limit:, if_limit: UNCHECKED)
      result(client.connection.transmit(command(Tube.key(:con, key), limit, if_limit)))
    end

    # Registers +key+'s limit with the connection, which sends it now and
    # again on every new socket: a #set with +if_limit: nil+, so it changes
    # nothing if the key has one. A tuber that restarts drops every
    # connection, so the reconnect puts back a limit the restart cleared,
    # before the command that found the connection gone. One changed by hand
    # stays.
    #
    # Since a key that has a limit keeps it, changing the value given here
    # changes nothing until the key has none: change a key's limit with #set.
    # A later default for the same key replaces this one on later reconnects.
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
    # @return [Tuber::Cons::SetResult] As for #set: +applied?+ false when the
    #   key had a limit set already
    # @raise [ArgumentError] A nil limit (a default can't clear one), or a
    #   value tuber would refuse. Nothing is sent or registered.
    # @raise [Tuber::UnknownCommandError] The server has no con-set
    # @example At boot
    #   tuber.cons.default("shopify", limit: 4)
    # @api public
    def default(key, limit:)
      raise ArgumentError, "a default can't clear a limit: give one" if limit.nil?

      key = Tube.key(:con, key)
      result(client.connection.transmit_default("con:#{key}", command(key, limit, nil)))
    end

    # A key's limit and jobs now.
    #
    # Its fields: +key+; +limit+, the limit in force, and +limit_set+, true
    # when that was set on the key, false when it comes from its jobs' `:N`;
    # +reserved+, its reserved jobs, which Tuber up to 0.30.0 calls +running+;
    # and +ready+, its ready jobs in any tube.
    #
    # @param [String] key The `con:` key
    # @return [Tuber::StatStruct, nil] nil for a key with no limit set and no
    #   ready or reserved jobs
    # @raise [ArgumentError] +key+ isn't a key tuber would take
    # @raise [Tuber::UnknownCommandError] The server is a tuber older than
    #   0.22.0. From beanstalkd it's Tuber::BadFormatError.
    # @example
    #   stats = tuber.cons.stats("shopify")
    #   stats.limit    # => 4
    #   stats.reserved # => 3
    # @api public
    def stats(key)
      StatStruct.from_hash(client.connection.transmit("stats-con #{Tube.key(:con, key)}")[:body],
                           { 'running' => 'reserved' })
    rescue Tuber::NotFoundError
      nil
    end

    # The keys that have a limit set. Keys named only by their jobs aren't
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
    def command(key, limit, if_limit)
      line = "con-set #{key} limit=#{value(:limit, limit)}"
      line += " if-limit=#{value(:if_limit, if_limit)}" unless if_limit.equal?(UNCHECKED)
      line
    end

    # A limit: a whole number up to Tube::MAX_NUMBER, or nil for `-`.
    #
    # @return [String]
    # @raise [ArgumentError]
    def value(name, limit)
      limit.nil? ? '-' : Tube.number(name, limit)
    end

    # @return [Tuber::Cons::SetResult] What a con-set's reply says
    def result(res)
      SetResult.new(res[:body]['limit'], res[:status] == 'CON_SET')
    end
  end
end
