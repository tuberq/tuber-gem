# frozen_string_literal: true

class Tuber
  # Beanstalk tube which contains jobs which can be inserted, reserved, et al.
  class Tube

    # @!attribute name
    #   @return [String] name of the tube
    # @!attribute client
    #   @return [Tuber] returns the client instance
    attr_reader :name, :client

    # Fetches the specified tube.
    #
    # @param [Tuber] client The tuber client instance.
    # @param [String] name The name for this tube.
    # @example
    #  Tuber::Tube.new(@client, 'tube-name')
    #
    def initialize(client, name)
      @client = client
      @name = name.to_s
      @mutex = Mutex.new
    end

    # Delegates transmit to the connection object.
    #
    # @see Tuber::Connection#transmit
    def transmit(command, options={})
      # Empty **options must not be forwarded: on Ruby 2.7 it arrives as an
      # extra positional {} at the receiver.
      return client.connection.transmit(command) if options.empty?
      client.connection.transmit(command, **options)
    end

    # Inserts job with specified body onto tube.
    #
    # @param [String] body The data to store with this job.
    # @param [Hash{String => Integer}] options The settings associated with this job.
    # @option options [Integer] pri priority for this job
    # @option options [Integer] ttr time to respond for this job
    # @option options [Integer] delay delay for this job
    # @option options [String, Array] idp idempotency key, or [key, ttl] pair
    # @option options [String, Array] con concurrency key, or [key, limit] pair
    # @option options [String] grp group key for this job
    # @option options [String] aft after-group key (run after group completes)
    # @return [Hash{String => String, Number}] beanstalkd command response
    # @raise [ArgumentError] An option tuber would refuse, or that would break
    #   the command line: see Tube.tags and Tube.number. Nothing was sent.
    # @example
    #   @tube.put "data", pri: 1000, ttr: 10, delay: 5
    #   @tube.put "data", idp: "report", con: ["db", 3], grp: "batch-1", aft: "batch-0"
    #
    # @api public
    def put(body, options={})
      serialized_body = config.job_serializer.call(body)

      options = {
        :pri   => config.default_put_pri,
        :delay => config.default_put_delay,
        :ttr   => config.default_put_ttr
      }.merge(options)

      # Built, and so checked, before anything is sent.
      numbers = %i[pri delay ttr].map { |name| Tube.number(name, options[name]) }
      cmd_options = "#{numbers.join(' ')} #{serialized_body.bytesize}"
      tags = Tube.tags(options)
      cmd_options = "#{cmd_options} #{tags.join(' ')}" if tags.any?

      safe_use { transmit("put #{cmd_options}\r\n#{serialized_body}") }
    end

    # Keys for idp:, con:, grp: and aft: follow tuber's tube-name rules
    # (is_valid_key in tuber's src/protocol.rs).
    KEY = %r{\A[A-Za-z0-9+/;.$_()][A-Za-z0-9\-+/;.$_()]*\z}

    # Longest key tuber takes, in bytes.
    MAX_KEY_BYTES = 200

    # Largest pri, delay, ttr, idp: TTL or con: limit: tuber and beanstalkd
    # read each as an unsigned 32-bit number.
    MAX_NUMBER = 2**32 - 1

    # The tags a put carries for its :idp, :con, :grp and :aft options.
    # Tuber::Schedules builds its entries' tags here too: every fire is a put
    # carrying them.
    #
    # Each value is checked first, so nothing goes out that tuber would
    # refuse or that would break the command line. A key holding a CRLF
    # would otherwise end the put early, and the rest of the key would run
    # as commands.
    #
    # @param [Hash] options Put options, as for #put
    # @return [Array<String>] e.g. ["idp:report:300", "con:api"]
    # @raise [ArgumentError] A value tuber would refuse
    # @api private
    def self.tags(options)
      tags = []
      tags << keyed_tag(:idp, options[:idp], min: 0) if options[:idp]
      tags << keyed_tag(:con, options[:con], min: 1) if options[:con]
      tags << "grp:#{key(:grp, options[:grp])}" if options[:grp]
      tags << "aft:#{key(:aft, options[:aft])}" if options[:aft]
      if options[:grp] && options[:grp].to_s == options[:aft].to_s
        raise ArgumentError, "grp: and aft: are both #{options[:grp].to_s.inspect}: " \
                             "a job that waits for its own group would never run"
      end
      tags
    end

    # A put's pri, delay or ttr, checked: digits only, at most MAX_NUMBER.
    # Anything that prints as such passes, as before, e.g. an
    # ActiveSupport::Duration.
    #
    # @param [Symbol] name The option, for the error message
    # @param [Object] value Its value
    # @return [String]
    # @raise [ArgumentError] It isn't a whole number tuber would take
    # @api private
    def self.number(name, value)
      text = value.to_s
      return text if text.match?(/\A\d+\z/) && text.to_i <= MAX_NUMBER

      raise ArgumentError, "invalid #{name}: #{value.inspect}: a whole number from 0 to #{MAX_NUMBER}"
    end

    # A key, checked against KEY and MAX_KEY_BYTES.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.key(name, value)
      text = value.to_s
      return text if text.bytesize <= MAX_KEY_BYTES && text.match?(KEY)

      raise ArgumentError, "invalid #{name}: key #{value.inspect}: up to #{MAX_KEY_BYTES} bytes of letters, " \
                           "digits and - + / ; . $ _ ( ), not starting with -"
    end

    # An idp: or con: tag: a key, or a [key, n] pair with n at least +min+.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.keyed_tag(name, value, min:)
      return "#{name}:#{key(name, value)}" unless value.is_a?(Array)

      unless value.size == 2
        raise ArgumentError, "invalid #{name}: #{value.inspect}: a key, or a [key, #{name == :idp ? 'ttl' : 'limit'}] pair"
      end
      raw_key, n = value
      n = number(name, n)
      raise ArgumentError, "invalid #{name}: #{value.inspect}: the limit must be at least #{min}" if n.to_i < min

      "#{name}:#{key(name, raw_key)}:#{n}"
    end
    private_class_method :keyed_tag

    # Peek at next job within this tube in given `state`.
    #
    # @param [String] state The job state to peek at (`ready`, `buried`, `delayed`)
    # @return [Tuber::Job] The next job within this tube.
    # @example
    #  @tube.peek(:ready) # => <Tuber::Job id=5 body=foo>
    #
    # @api public
    def peek(state)
      safe_use do
        res = transmit("peek-#{state}")
        Job.new(client, res)
      end
    rescue Tuber::NotFoundError
      # Return nil if not found
      nil
    end

    # Reserves the next job from tube.
    #
    # @param [Integer] timeout Number of seconds before timing out
    # @param [Proc] block Callback to perform on reserved job
    # @yield [job] Job that was reserved.
    # @return [Tuber::Job] Job that was reserved.
    # @example
    #  @tube.reserve # => <Tuber::Job id=5 body=foo>
    #
    # @api public
    def reserve(timeout=nil, &block)
      client.tubes.watch!(self.name)
      client.tubes.reserve(timeout, &block)
    end

    # Kick specified number of jobs from buried to ready state.
    #
    # @param [Integer] bounds The number of jobs to kick.
    # @return [Hash{String => String, Number}] Beanstalkd command response
    # @example
    #   @tube.kick(5)
    #
    # @api public
    def kick(bounds=1)
      safe_use { transmit("kick #{bounds}") }
    end

    # Returns related stats for this tube.
    #
    # @return [Tuber::StatStruct] Struct of tube related values
    # @example
    #  @tube.stats.current_jobs_delayed # => 24
    #
    # @api public
    def stats
      res = transmit("stats-tube #{name}")
      StatStruct.from_hash(res[:body])
    end

    # Pause the execution of this tube for specified `delay`.
    #
    # @param [Integer] delay Number of seconds to delay tube execution
    # @return [Array<Hash{String => String, Number}>] Beanstalkd command response
    # @example
    #   @tube.pause(10)
    #
    # @api public
    def pause(delay)
      transmit("pause-tube #{name} #{delay}")
    end

    # Atomically deletes all jobs from the tube.
    #
    # @return [Integer] Number of jobs flushed
    # @example
    #   @tube.flush # => 5
    #
    # @api public
    def flush
      res = transmit("flush-tube #{name}")
      res[:id].to_i
    end

    # Atomically deletes all buried jobs from the tube. Ready, delayed, and
    # reserved jobs are left untouched. (Tuber only.)
    #
    # @return [Integer] Number of buried jobs flushed
    # @example
    #   @tube.flush_buried # => 3
    #
    # @api public
    def flush_buried
      res = transmit("flush-buried #{name}")
      res[:id].to_i
    end

    # Clears all unreserved jobs in all states from the tube
    #
    # @example
    #   @tube.clear
    #
    def clear
      client.tubes.watch!(self.name)
      %w(delayed buried ready).each do |state|
        while job = self.peek(state.to_sym)
          begin
            job.delete
          rescue Tuber::UnexpectedResponse, Tuber::NotFoundError
            # swallow any issues
          end
        end
      end
      client.tubes.ignore(name)
    rescue Tuber::NotIgnoredError
      # swallow any issues
    end

    # String representation of tube.
    #
    # @return [String] Representation of tube including name.
    # @example
    #  @tube.to_s # => "#<Tuber::Tube name=foo>"
    #
    def to_s
      "#<Tuber::Tube name=#{name.inspect}>"
    end
    alias :inspect :to_s

    protected

    # Transmits a beanstalk command that requires this tube to be set as used.
    #
    # @param [Proc] block Beanstalk command to transmit.
    # @return [Object] Result of block passed
    # @example
    #  safe_use { transmit("kick 1") }
    #    # => "Response to kick command"
    #
    def safe_use(&block)
      @mutex.lock
      client.tubes.use(self.name)
      yield
    ensure
      @mutex.unlock
    end

    # Returns configuration options for tuber
    #
    # @return [Tuber::Configuration] configuration object
    def config
      Tuber.configuration
    end
  end # Tube
end # Tuber
