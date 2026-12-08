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
    # @example
    #   @tube.put "data", pri: 1000, ttr: 10, delay: 5
    #   @tube.put "data", idp: "report", con: ["db", 3], grp: "batch-1", aft: "batch-0"
    #
    # @api public
    def put(body, options={})
      safe_use do
        serialized_body = config.job_serializer.call(body)
        transmit("put #{put_args(serialized_body, options)}\r\n#{serialized_body}")
      end
    end

    # Inserts many jobs onto the tube, in order.
    #
    # On a Tuber with put-batch they go a chunk at a time, up to 1000 jobs
    # (or 16 MiB) per command, so a chunk costs one round trip and, on a
    # strict-durability server, one fsync. Elsewhere (beanstalkd, tuber up to
    # 0.17) the gem sends one put per job. Results and errors are the same on
    # every server.
    #
    # Jobs are tried in order and the first refusal stops the call, so what
    # got in is always the first jobs. The refusal raises the error #put
    # would, with #inserted holding the results of the jobs before it: the
    # rest are +jobs.drop(error.inserted.size)+. A DRAINING server is waited
    # on and the refused job resent, as for #put.
    #
    # A dropped connection raises the socket error, as for #put, without
    # resending: the last chunk sent may or may not have got in. Jobs with
    # +idp:+ keys can be resent whole.
    #
    # @param [Array<Array>] jobs [body, options] pairs, each as #put takes
    #   them; options may be left out. A Hash is not a pair: bodies can be
    #   Hashes, so one couldn't be told from its options.
    # @return [Array<Hash{Symbol => String}>] one result per job, each what
    #   #put returns: +state: "READY"+ (or the original's state) for an +idp:+
    #   duplicate. An empty list returns [] without sending anything.
    # @raise [Tuber::UnexpectedResponse] The error #put would raise, e.g.
    #   OutOfStorageError, with #inserted set
    # @raise [Tuber::JobTooBigError] A body is over the server's max-job-size.
    #   No job was sent, and #inserted is [].
    # @raise [ArgumentError] A job isn't a [body, options] pair. Nothing was sent.
    # @example
    #   @tube.put_batch([["body 1", { pri: 10 }], ["body 2", { idp: "report-42" }], ["body 3"]])
    #     # => [{status: "INSERTED", id: "41"}, {status: "INSERTED", id: "7", state: "READY"}, ...]
    #
    # @api public
    def put_batch(jobs)
      prepared = jobs.each_with_index.map do |job, index|
        unless job.is_a?(Array) && (1..2).cover?(job.size) && (job[1].nil? || job[1].is_a?(Hash))
          raise ArgumentError, "put_batch takes [body, options] pairs, but job #{index} is #{job.inspect[0, 100]}"
        end

        body, options = job
        serialized_body = config.job_serializer.call(body)
        [put_args(serialized_body, options || {}), serialized_body]
      end
      return [] if prepared.empty?

      safe_use { client.connection.put_batch(prepared) }
    end

    # The tags a put carries for its :idp, :con, :grp and :aft options.
    # Tuber::Schedules builds its entries' tags here too: every fire is a put
    # carrying them.
    #
    # @param [Hash] options Put options, as for #put
    # @return [Array<String>] e.g. ["idp:report:300", "con:api"]
    # @api private
    def self.tags(options)
      tags = []
      if options[:idp]
        tags << (options[:idp].is_a?(Array) ? "idp:#{options[:idp].join(':')}" : "idp:#{options[:idp]}")
      end
      if options[:con]
        tags << (options[:con].is_a?(Array) ? "con:#{options[:con].join(':')}" : "con:#{options[:con]}")
      end
      tags << "grp:#{options[:grp]}" if options[:grp]
      tags << "aft:#{options[:aft]}" if options[:aft]
      tags
    end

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

    # The arguments of a put: "<pri> <delay> <ttr> <bytes> [tags]", with the
    # configured defaults for the options not given.
    #
    # @param [String] serialized_body The body as it will be sent
    # @param [Hash] options Put options, as for #put
    # @return [String]
    def put_args(serialized_body, options)
      options = {
        :pri   => config.default_put_pri,
        :delay => config.default_put_delay,
        :ttr   => config.default_put_ttr
      }.merge(options)

      args = "#{options[:pri]} #{options[:delay]} #{options[:ttr]} #{serialized_body.bytesize}"
      tags = Tube.tags(options)
      tags.any? ? "#{args} #{tags.join(' ')}" : args
    end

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
