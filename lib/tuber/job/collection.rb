# frozen_string_literal: true

class Tuber
  # Exception to stop processing jobs during a `process!` loop.
  # Simply `raise AbortProcessingError` in any job process handler to stop the processing loop.
  class AbortProcessingError < RuntimeError; end

  # Represents collection of job-related commands.
  class Jobs

    # @!attribute processors
    #   @return [Array<Proc>] returns Collection of proc to handle beanstalkd jobs
    # @!attribute client
    #   @return [Tuber] returns the client instance
    # @!attribute current_job
    #   @return [Tuber] returns the currently processing job in the process loop
    attr_reader :processors, :client, :current_job

    # Number of retries to process a job.
    MAX_RETRIES = 3

    # Delay in seconds before to make job ready again.
    RELEASE_DELAY = 1

    # Number of seconds to wait for a job before checking a different server.
    RESERVE_TIMEOUT = nil

    # Creates new jobs instance.
    #
    # @param [Tuber] client The tuber client instance.
    # @example
    #  Tuber::Jobs.new(@client)
    #
    def initialize(client)
      @client = client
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

    # Peek (or find) job by id from beanstalkd.
    #
    # @param [Integer] id Job id to find
    # @return [Tuber::Job] Job matching given id
    # @example
    #   @tuber.jobs[123] # => <Tuber::Job>
    #   @tuber.jobs.find(123) # => <Tuber::Job>
    #   @tuber.jobs.peek(123) # => <Tuber::Job>
    #
    # @api public
    def find(id)
      res = transmit("peek #{id}")
      Job.new(client, res)
    rescue Tuber::NotFoundError
      nil
    end
    alias_method :peek, :find
    alias_method :[], :find

    # Extends the ttr of every job currently reserved by this connection.
    #
    # A single heartbeat for a whole +reserve_batch+ window: the server already
    # tracks the reserved set per connection, so no ids are sent and jobs that
    # were already deleted, released, buried or lost to a ttr timeout are simply
    # absent. Each job keeps its own ttr; deadlines are extended individually.
    #
    # The returned count is how many jobs the connection *actually* still holds.
    # If it is lower than expected, jobs hit their ttr and went back to the queue
    # while the worker was busy.
    #
    # @return [Integer] Number of held jobs whose deadline was extended
    # @example
    #   @tuber.jobs.touch_all # => 10
    #
    # @api public
    def touch_all
      transmit("touch-all")[:id].to_i
    end

    # Lists the jobs this connection has reserved, whatever their tubes: a job
    # that isn't there is no longer its own, most often as its ttr ran out.
    # (Tuber after 0.30.0.)
    #
    # Each has the stats Tuber::Job#reserve_stats has, with its +id+,
    # +time_reserved+ and +time_left+.
    #
    # @return [Array<Tuber::StatStruct>]
    # @raise [Tuber::UnknownCommandError] The server has no list-reserved
    # @example
    #   @tuber.jobs.list_reserved.map { |job| [job.id, job.time_left] }
    #     # => [[42, 118], [43, 5]]
    #
    # @api public
    def list_reserved
      ReplyBody.jobs(transmit('list-reserved')[:body])
    end

    # Register a processor to handle beanstalkd job on particular tube.
    #
    # @param [String] tube_name Tube name
    # @param [Hash{String=>RuntimeError}] options settings for processor
    # @param [Proc] block Process beanstalkd job
    # @option options [Integer] max_retries Number of retries to process a job
    # @option options [Array<RuntimeError>] retry_on Collection of errors to rescue and re-run processor
    #
    # @example
    #   @beanstalk.jobs.register('some-tube', :retry_on => [SomeError]) do |job|
    #     do_something(job)
    #   end
    #
    #   @beanstalk.jobs.register('other-tube') do |job|
    #     do_something_else(job)
    #   end
    #
    # @api public
    def register(tube_name, options={}, &block)
      @processors ||= {}
      max_retries = options[:max_retries] || MAX_RETRIES
      retry_on = Array(options[:retry_on])
      @processors[tube_name.to_s] = { :block => block, :retry_on => retry_on, :max_retries => max_retries }
    end

    # Sets flag to indicate that process loop should stop after current job
    def stop!
      @stop = true
    end

    # Returns whether the process loop should stop
    #
    # @return [Boolean] if true the loop should stop after current processing
    def stop?
      !!@stop
    end

    # Watch, reserve, process and delete or bury or release jobs.
    #
    # A handler may release, bury or delete its own job; the loop then leaves
    # the job as the handler left it.
    #
    # From a tuber that sends each job's stats with it (see
    # Tuber::Job#reserve_stats), the loop sends no stats-job to pick a job's
    # handler, or to release or bury it. From beanstalkd or an older tuber,
    # each of those costs one.
    #
    # A job the loop buries has the class of the error that did it as its
    # reason (see Tuber::Job#bury), in its +stats.bury_reason+.
    #
    # @param [Hash{String => Integer}] options Settings for processing
    # @option options [Integer] release_delay Delay in seconds before to make job ready again
    # @option options [Integer] reserve_timeout Number of seconds to wait for a job before checking a different server
    # @option options [Numeric] touch_every Seconds between touches of a job while its handler runs, so that
    #   its ttr can be shorter than the handler takes (see Tuber::Job#touch_every). Not touched without it.
    # @raise [ArgumentError] +touch_every+ isn't a number over 0. No job was reserved.
    #
    # @api public
    def process!(options={})
      release_delay = options.delete(:release_delay) || RELEASE_DELAY
      reserve_timeout = options.delete(:reserve_timeout) || RESERVE_TIMEOUT
      touch_every = options.delete(:touch_every)
      Job.check_touch_every(touch_every) if touch_every
      client.tubes.watch!(*processors.keys)
      failure = nil # the first error since @current_job was reserved
      while !stop? do
        begin
          @current_job = client.tubes.reserve(reserve_timeout)
          failure = nil
          processor = processors[@current_job.tube]
          begin
            if touch_every
              @current_job.touch_every(touch_every) { processor[:block].call(@current_job) }
            else
              processor[:block].call(@current_job)
            end
            # Deleting a job the handler released, buried or deleted would
            # undo what it did.
            @current_job.delete unless @current_job.settled?
          rescue *processor[:retry_on] => e
            failure = e
            # A job the handler settled before raising is left as it left it.
            # One still held has its count of releases in the stats it was
            # reserved with, if the server sent them: only the holder can
            # release it. Its pri is left to Job#release, which asks for it
            # if a duplicate put may have raised it; from stats-job, it's
            # the pri now.
            unless @current_job.settled?
              held = @current_job.reserve_stats
              if held && !held.releases.nil?
                releases, options = held.releases, {}
              else
                stats = @current_job.stats
                releases, options = stats.releases, { :pri => stats.pri }
              end
              if releases < processor[:max_retries]
                @current_job.release(options.merge(:delay => release_delay))
              end
            end
          end
        rescue AbortProcessingError => e
          failure ||= e
          break
        rescue Tuber::JobNotReserved, Tuber::NotFoundError, Tuber::TimedOutError => e
          failure ||= e
          # The while checks stop? before the next reserve; a retry wouldn't.
          retry unless stop?
        rescue StandardError => e # handles unspecified errors
          failure ||= e
          # Burying a job the handler settled would raise, out of the loop.
          @current_job.bury(:reason => failure) if @current_job && !@current_job.settled?
        rescue Exception => e # NotImplementedError or Interrupt, say: it ends the loop
          failure ||= e
          raise
        ensure # bury if still reserved; a job settled above needs no asking
          if @current_job && !@current_job.settled? && @current_job.exists? && @current_job.reserved?
            @current_job.bury(:reason => failure)
          end
          @current_job = nil
        end
      end
    end # process!
  end # Jobs
end # Tuber
