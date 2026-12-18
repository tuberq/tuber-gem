# frozen_string_literal: true

class Tuber
  # Beanstalk tube which contains jobs which can be inserted, reserved, et al.
  class Tube

    # What Tuber up to 0.30.0 calls some of #stats, and their names after it.
    RENAMED_STATS = %w[ready reserved delayed buried deleted].to_h do |state|
      ["total_idp_dedups_#{state}", "total_deduped_#{state}"]
    end.freeze
    private_constant :RENAMED_STATS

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
    # Threads can share a client and put to different tubes: each job goes to
    # its own tube. From Tuber 0.32.0 the put says which, in one round trip.
    # Otherwise a `use` goes first when the tube isn't the one in use, and
    # other threads' puts wait for the two.
    #
    # @param [String] body The data to store with this job.
    # @param [Hash{String => Integer}] options The settings associated with this job.
    # @option options [Integer] pri priority for this job
    # @option options [Integer] ttr time to respond for this job
    # @option options [Integer] delay delay for this job
    # @option options [String, Array] idp idempotency key: no other job with it
    #   is queued in this tube until this one is deleted. As [key, ttl], until
    #   that many seconds after. As [key, :until_reserved], only until a worker
    #   reserves this one (Tuber 0.33.0+: an older one refuses the put)
    # @option options [String, Array] con concurrency key, or [key, limit] pair
    # @option options [String] rate rate key: how often its jobs start is set
    #   with Tuber::Rates#set (Tuber 0.24.0+: an older one refuses the put)
    # @option options [String] grp group key for this job
    # @option options [String] aft after-group key (run after group completes)
    # @return [Hash{String => String, Number}] beanstalkd command response
    # @raise [ArgumentError] An option tuber would refuse, or that would break
    #   the command line: see Tube.tags and Tube.number. Nothing was sent.
    # @example
    #   @tube.put "data", pri: 1000, ttr: 10, delay: 5
    #   @tube.put "data", idp: "report", con: ["db", 3], grp: "batch-1", aft: "batch-0"
    #   @tube.put "data", idp: ["product-7", :until_reserved]
    #
    # @api public
    def put(body, options={})
      serialized_body = config.job_serializer.call(body)
      # Built, and so checked, before anything is sent.
      args = put_args(serialized_body, options)
      client.connection.put(name, args, serialized_body) { client.tubes.use(name) }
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
    # would. A DRAINING server is waited on and the refused job resent, as
    # for #put.
    #
    # A dropped connection raises the socket error, as for #put, or
    # Tuber::NotConnected when the reconnect after it fails. Nothing is
    # resent: the jobs sent last may or may not have got in.
    #
    # Whichever it is, the error is tagged Tuber::PutBatchFailure, keeping
    # its class: #inserted holds the results of the jobs that got in, and
    # #in_doubt says how many after them may have. The jobs after those were
    # never sent. Rescue it to send those again, and only those.
    #
    # @param [Array<Array>] jobs [body, options] pairs, each as #put takes
    #   them; options may be left out. A Hash is not a pair: bodies can be
    #   Hashes, so one couldn't be told from its options.
    # @return [Array<Hash{Symbol => String}>] one result per job, each what
    #   #put returns: +state: "READY"+ (or the original's state, or "KICKED"
    #   if it was buried) for an +idp:+ duplicate. An empty list returns []
    #   without sending anything.
    # @raise [Tuber::UnexpectedResponse] The error #put would raise, e.g.
    #   OutOfStorageError. A Tuber::PutBatchFailure.
    # @raise [Tuber::JobTooBigError] A body is over the server's max-job-size.
    #   No job was sent, and #inserted is [].
    # @raise [EOFError, SystemCallError, IOError, Tuber::NotConnected] The
    #   connection failed. A Tuber::PutBatchFailure.
    # @raise [ArgumentError] A job isn't a [body, options] pair, or has an
    #   option #put would refuse. Nothing was sent.
    # @example
    #   @tube.put_batch([["body 1", { pri: 10 }], ["body 2", { idp: "report-42" }], ["body 3"]])
    #     # => [{status: "INSERTED", id: "41"}, {status: "INSERTED", id: "7", state: "READY"}, ...]
    # @example Sending again only what never went
    #   begin
    #     @tube.put_batch(jobs)
    #   rescue Tuber::PutBatchFailure => e
    #     retry_later(jobs.drop(e.inserted.size + e.in_doubt))
    #   end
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

      client.connection.hold_tube do
        client.connection.put_batch(name, prepared) { client.tubes.use(name) }
      end
    end

    # Keys for idp:, con:, rate:, grp: and aft: follow tuber's tube-name rules
    # (is_valid_key in tuber's src/protocol.rs).
    KEY = %r{\A[A-Za-z0-9+/;.$_()][A-Za-z0-9\-+/;.$_()]*\z}

    # Longest key tuber takes, in bytes.
    MAX_KEY_BYTES = 200

    # Largest pri, delay, ttr, idp: TTL or con: limit: tuber and beanstalkd
    # read each as an unsigned 32-bit number.
    MAX_NUMBER = 2**32 - 1

    # The tags a put carries for its :idp, :con, :rate, :grp and :aft options.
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
      tags << idp_tag(options[:idp]) if options[:idp]
      tags << con_tag(options[:con]) if options[:con]
      tags << rate_tag(options[:rate]) if options[:rate]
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
    # @param [String] other What else the option takes, for the error message
    # @return [String]
    # @raise [ArgumentError] It isn't a whole number tuber would take
    # @api private
    def self.number(name, value, other = nil)
      text = value.to_s
      return text if text.match?(/\A\d+\z/) && text.to_i <= MAX_NUMBER

      raise ArgumentError, "invalid #{name}: #{value.inspect}: a whole number from 0 to #{MAX_NUMBER}" \
                           "#{", or #{other}" if other}"
    end

    # A time as tuber takes one, to the nanosecond it keeps: a page of
    # #list_buried goes on from the exact time the last one ended at.
    #
    # @param [Symbol] name The option, for the error message
    # @param [Time, DateTime, Date, String] value A String in ISO 8601
    # @return [String]
    # @raise [ArgumentError] It isn't a time
    # @api private
    def self.time(name, value)
      time = value.is_a?(String) ? Time.iso8601(value) : value
      time = time.to_time if !time.is_a?(Time) && time.respond_to?(:to_time)
      raise ArgumentError unless time.is_a?(Time)

      time.getutc.iso8601(9)
    rescue ArgumentError
      raise ArgumentError, "invalid #{name}: #{value.inspect}: a Time, or one in ISO 8601"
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

    # A tube's name as it goes into a command, checked as a key is: tube names
    # follow the same rules. One with a space or a CRLF would end the name
    # early, and the rest would run as an argument, or a command of its own:
    # `use jobs\r\nflush-tube default` empties the default tube.
    #
    # @param [String, Symbol] value
    # @return [String]
    # @raise [Tuber::InvalidTubeName] It isn't a name tuber would take
    # @api private
    def self.tube_name(value)
      text = value.to_s
      return text if text.bytesize <= MAX_KEY_BYTES && text.b.match?(KEY)

      raise InvalidTubeName, "Tube cannot be named #{text.inspect[0, 100]}: up to #{MAX_KEY_BYTES} bytes of " \
                             "letters, digits and - + / ; . $ _ ( ), not starting with -"
    end

    # An idp: tag: a key, a [key, ttl] pair, or [key, :until_reserved]. The
    # last can be a String too, as from a config file, spelt either way.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.idp_tag(value)
      return "idp:#{key(:idp, value)}" unless value.is_a?(Array)
      unless value.size == 2
        raise ArgumentError, "invalid idp: #{value.inspect}: a key, a [key, ttl] pair or [key, :until_reserved]"
      end

      raw_key, held = value
      held = held.to_s.tr('_', '-') == 'until-reserved' ? 'until-reserved' : number(:idp, held, ':until_reserved')
      "idp:#{key(:idp, raw_key)}:#{held}"
    end
    private_class_method :idp_tag

    # A con: tag: a key, or a [key, limit] pair.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.con_tag(value)
      return "con:#{key(:con, value)}" unless value.is_a?(Array)
      raise ArgumentError, "invalid con: #{value.inspect}: a key, or a [key, limit] pair" unless value.size == 2

      raw_key, limit = value
      limit = number(:con, limit)
      raise ArgumentError, "invalid con: #{value.inspect}: the limit must be at least 1" if limit.to_i < 1

      "con:#{key(:con, raw_key)}:#{limit}"
    end
    private_class_method :con_tag

    # A rate: tag: a key with no number, unlike idp: and con:, so a pair gets
    # an error saying where the number goes.
    #
    # @return [String]
    # @raise [ArgumentError]
    # @api private
    def self.rate_tag(value)
      if value.is_a?(Array)
        raise ArgumentError, "invalid rate: #{value.inspect}: a key on its own. Set its interval with Tuber::Rates#set"
      end

      "rate:#{key(:rate, value)}"
    end
    private_class_method :rate_tag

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

    # Kicks buried jobs back to ready, the longest buried first, and with a
    # +:reason+ only those buried for it. Unlike #kick it never kicks delayed
    # jobs. (Tuber after 0.30.0.)
    #
    # To kick a lot of jobs a few at a time, give each call the time you
    # started as +:before+, until one returns 0. A job that fails again is
    # buried again behind the rest, so without it the calls come round to the
    # same jobs and never run out.
    #
    # @param [Integer] count The most jobs to kick
    # @param [Time, String] before Kick only jobs buried before this (Tuber
    #   0.32.0+)
    # @param [Exception, Class, String] reason As given to Tuber::Job#bury,
    #   and matched whole
    # @return [Integer] Number of jobs kicked
    # @raise [Tuber::UnknownCommandError] The server has no kick-buried
    # @raise [Tuber::BadFormatError] The server has no +before+: none were
    #   kicked
    # @raise [ArgumentError] A count, time or reason tuber would refuse
    # @example
    #   @tube.kick_buried(1000, reason: KeyError) # => 12
    # @example Kicking every buried job, 100 at a time
    #   started = Time.now
    #   sleep 10 until @tube.kick_buried(100, before: started).zero?
    #
    # @api public
    def kick_buried(count = 1, before: nil, reason: nil)
      command = "kick-buried #{Tube.tube_name(name)} #{Tube.number(:count, count)}"
      command += " before=#{Tube.time(:before, before)}" if before
      command += " reason=#{Job.reason(reason)}" if reason
      transmit(command)[:id].to_i
    end

    # Lists buried jobs, the longest buried first, which is the order they're
    # kicked in. (Tuber after 0.30.0.)
    #
    # Each has the stats Tuber::Job#reserve_stats has, with its +id+,
    # +buried_at+ (a Time) and +bury_reason+ (nil for none). Not its body,
    # which <tt>client.jobs.find(id)</tt> gives.
    #
    # It's one page: up to 1000 jobs, the server's most. For the next, give
    # the last one's +buried_at+ as +after+, until a page is empty. Jobs can be
    # kicked or deleted between pages.
    #
    # @param [Integer] limit The most jobs to list, 1 to 1000 (default 1000)
    # @param [Time, String] after List only jobs buried after this
    # @param [Exception, Class, String] reason List only jobs buried for this,
    #   as given to Tuber::Job#bury, and matched whole
    # @return [Array<Tuber::StatStruct>] Empty if there are none, or no such tube
    # @raise [Tuber::UnknownCommandError] The server has no list-jobs
    # @raise [Tuber::BadFormatError] The limit is 0 or over the server's most
    # @raise [ArgumentError] An option that isn't of its kind
    # @example
    #   @tube.list_buried.map(&:bury_reason).tally
    #     # => {"Net::ReadTimeout"=>41, "KeyError"=>3}
    #   @tube.list_buried(after: deployed_at, reason: KeyError).map(&:id)
    #     # => [42, 57]
    #
    # @api public
    def list_buried(limit: nil, after: nil, reason: nil)
      command = "list-jobs #{Tube.tube_name(name)} buried"
      command += " limit=#{Tube.number(:limit, limit)}" if limit
      command += " after=#{Tube.time(:after, after)}" if after
      command += " reason=#{Job.reason(reason)}" if reason
      ReplyBody.jobs(transmit(command)[:body])
    end

    # Returns related stats for this tube.
    #
    # From Tuber 0.25.0 they have how long its jobs wait to start
    # (+time_ready_*+), are held by a worker (+time_reserved_*+) and take from
    # put to delete (+time_total_*+), in seconds. Some of those are Hashes:
    # +time_ready_within+, and the same of the other two, counts the jobs that
    # took up to each time; +time_reserved_groups+ has the typical time of
    # each kind of job and its share of them; and +time_reserved_recent+
    # counts the recent times. An older server sends none, so each is nil.
    #
    # +total_deduped_ready+, +_reserved+, +_delayed+, +_buried+ and +_deleted+
    # count the puts that queued nothing because a job had their `idp:` key, by
    # that job's state. Tuber up to 0.30.0 calls them +total_idp_dedups_*+.
    #
    # @return [Tuber::StatStruct] Struct of tube related values
    # @example
    #  @tube.stats.current_jobs_delayed  # => 24
    #  @tube.stats.time_ready_p95        # => 1.835008
    #  @tube.stats.time_ready_within[30] # => 940, of time_ready_samples
    #  @tube.stats.time_reserved_groups  # => { 0.035 => 0.689, 5.82 => 0.311 }
    #
    # @api public
    def stats
      res = transmit("stats-tube #{Tube.tube_name(name)}")
      StatStruct.from_hash(res[:body], RENAMED_STATS)
    end

    # What an `idp:` key names in this tube, without putting a job to find
    # out: the job a put with the key would be a duplicate of. Tuber 0.23.0
    # and later.
    #
    # Its fields: +id+, the job's id; +state+, "ready", "reserved", "delayed"
    # or "buried", or "deleted" for a key in cooldown, whose job is gone;
    # +cooldown_left+, the seconds until the cooldown ends, 0 unless it's
    # deleted; +idempotency_until+, what ends the job's hold on the key,
    # "deleted" or, for one put with +:until_reserved+, "reserved" (Tuber
    # 0.33.0+, nil before); and +tube+ and +key+, as asked for.
    #
    # The answer can be out of date by the time a put follows it. To queue a
    # job unless one is queued, just put it with the key.
    #
    # @param [String] key The `idp:` key, as given to #put's +idp:+, on its own
    # @return [Tuber::StatStruct, nil] nil when the key names no job here, so
    #   a put with it would queue a new one. That's so while a job put with
    #   +:until_reserved+ is reserved.
    # @raise [ArgumentError] +key+ isn't a key tuber would take
    # @raise [Tuber::UnknownCommandError] The server is a tuber older than
    #   0.23.0. From beanstalkd it's Tuber::BadFormatError.
    # @example
    #   @tube.put "cover 9", idp: ["cover-9", 60]
    #   @tube.stats_idp("cover-9").state # => "ready"
    #   # once the job is deleted:
    #   @tube.stats_idp("cover-9").cooldown_left # => 60
    #
    # @api public
    def stats_idp(key)
      StatStruct.from_hash(transmit("stats-idp #{Tube.tube_name(name)} #{Tube.key(:idp, key)}")[:body])
    rescue Tuber::NotFoundError
      nil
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
      transmit("pause-tube #{Tube.tube_name(name)} #{delay}")
    end

    # Atomically deletes all jobs from the tube.
    #
    # @return [Integer] Number of jobs flushed
    # @example
    #   @tube.flush # => 5
    #
    # @api public
    def flush
      res = transmit("flush-tube #{Tube.tube_name(name)}")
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
      res = transmit("flush-buried #{Tube.tube_name(name)}")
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
    # configured defaults for the options not given, each value checked
    # (Tube.number, Tube.tags).
    #
    # @param [String] serialized_body The body as it will be sent
    # @param [Hash] options Put options, as for #put
    # @return [String]
    # @raise [ArgumentError] An option tuber would refuse, or that would break
    #   the command line
    def put_args(serialized_body, options)
      options = {
        :pri   => config.default_put_pri,
        :delay => config.default_put_delay,
        :ttr   => config.default_put_ttr
      }.merge(options)

      numbers = %i[pri delay ttr].map { |name| Tube.number(name, options[name]) }
      args = "#{numbers.join(' ')} #{serialized_body.bytesize}"
      tags = Tube.tags(options)
      tags.any? ? "#{args} #{tags.join(' ')}" : args
    end

    # Transmits a beanstalk command that requires this tube to be set as used.
    # Other threads' wait meanwhile, whatever their tube, as all of a client's
    # share its connection and so its used tube.
    #
    # @param [Proc] block Beanstalk command to transmit.
    # @return [Object] Result of block passed
    # @example
    #  safe_use { transmit("kick 1") }
    #    # => "Response to kick command"
    #
    def safe_use(&block)
      client.connection.hold_tube do
        client.tubes.use(self.name)
        yield
      end
    end

    # Returns configuration options for tuber
    #
    # @return [Tuber::Configuration] configuration object
    def config
      Tuber.configuration
    end
  end # Tube
end # Tuber
