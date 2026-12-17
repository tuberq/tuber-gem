# frozen_string_literal: true

# test/jobs_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Jobs do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @jobs = Tuber::Jobs.new(@beanstalk)
    @tube = @beanstalk.tubes.find('baz')
  end

  describe "for #find" do
    before do
      @time = Time.now.to_i
      @tube.put("foo find #{@time}")
      @job = @tube.peek(:ready)
    end

    it "should return job from id" do
      assert_equal "foo find #{@time}", @jobs.find(@job.id).body
    end

    it "should return job using peek" do
      assert_equal "foo find #{@time}", @jobs.find(@job.id).body
    end

    it "should return job using hash syntax" do
      assert_equal "foo find #{@time}", @jobs.find(@job.id).body
    end

    it "should return nil for invalid negative id" do
      assert_nil @jobs.find(10000) 
    end

    it "should return nil for invalid negative id" do
      assert_raises(Tuber::BadFormatError) { @jobs.find(-1) }
    end
  end # find

  describe "for #list_reserved" do
    it "lists the jobs this connection has reserved, and no other's" do
      require_bury_reasons! # they came together
      other = Tuber.new(tuber_address)
      tube = @beanstalk.tubes["gemtest.held.#{rand(1 << 30)}"]
      assert_equal [], @beanstalk.jobs.list_reserved

      3.times { |i| tube.put "held #{i}", ttr: 30 }
      jobs = Array.new(2) { tube.reserve(2) }
      other.tubes[tube.name].reserve(2)

      held = @beanstalk.jobs.list_reserved
      assert_equal jobs.map { |job| job.id.to_i }.sort, held.map(&:id).sort
      assert_equal [tube.name], held.map(&:tube).uniq
      assert_includes 25..30, held.first.time_left

      jobs.each(&:delete)
      assert_equal [], @beanstalk.jobs.list_reserved
    ensure
      other.close if other
      tube.flush if tube && bury_reasons?
    end
  end # list_reserved

  describe "for #touch_all" do
    before do
      require_tuber!
      @touch_tube = @beanstalk.tubes.find('touch_all_tube')
      @beanstalk.tubes.watch! 'touch_all_tube'
    end

    after do
      cleanup_tubes!(['touch_all_tube'], @beanstalk)
    end

    it "should return 0 when no jobs are held" do
      assert_equal 0, @beanstalk.jobs.touch_all
    end

    it "should count every job held by the connection" do
      3.times { |i| @touch_tube.put "touch all #{i}", :ttr => 5 }
      jobs = @beanstalk.tubes.reserve_batch(3)
      assert_equal 3, jobs.size
      assert_equal 3, @beanstalk.jobs.touch_all
      jobs.each(&:delete)
    end

    it "should exclude jobs the worker no longer holds" do
      2.times { |i| @touch_tube.put "touch all drop #{i}", :ttr => 5 }
      jobs = @beanstalk.tubes.reserve_batch(2)
      jobs.first.delete
      assert_equal 1, @beanstalk.jobs.touch_all
      jobs.last.delete
      assert_equal 0, @beanstalk.jobs.touch_all
    end

    it "should extend the ttr of held jobs" do
      @touch_tube.put "touch all ttr", :ttr => 3
      job = @beanstalk.tubes.reserve
      sleep 2
      assert_equal 1, @beanstalk.jobs.touch_all
      sleep 2
      assert_equal 'reserved', job.stats.state
      job.delete
    end
  end # touch_all

  describe "for #keep_alive" do
    before do
      @kept_tube = @beanstalk.tubes.find('keep_alive_tube')
      @beanstalk.tubes.watch! 'keep_alive_tube'
      @jobs = @beanstalk.jobs
      @logged = []
      logged = @logged
      @logger = Object.new
      @logger.define_singleton_method(:warn) { |message| logged << message }
      Tuber.configuration.logger = @logger
    end

    after do
      Tuber.configuration.logger = nil
      cleanup_tubes!(['keep_alive_tube'])
    end

    def reserve_kept(ttr, count = 1)
      count.times { |i| @kept_tube.put "kept #{i}", :ttr => ttr }
      Array.new(count) { @beanstalk.tubes.reserve(2) }
    end

    it "should keep a job past its ttr, and return what the block does" do
      job, = reserve_kept(2)
      assert_equal :worked, @jobs.keep_alive(:every => 0.5, :max => 60) { sleep 3; :worked }

      assert_equal 'reserved', job.stats.state
      assert_equal 0, job.stats.timeouts
      assert_empty @logged
      job.delete
    end

    it "should keep every job of a batch, and not miss those settled meanwhile" do
      jobs = reserve_kept(2, 4)
      @jobs.keep_alive(:every => 0.5, :max => 60) do
        sleep 1.2
        jobs[0].delete
        jobs[1].bury
        jobs[2].release(:delay => 100)
        sleep 2
      end

      assert_equal ['reserved', 0], [jobs[3].stats.state, jobs[3].stats.timeouts]
      assert_empty @logged
      jobs[3].delete
    end

    it "should stop after max, leaving the ttr to free the job and the block to finish" do
      job, = reserve_kept(2)
      other = Tuber.new(tuber_address)
      state = nil
      result = @jobs.keep_alive(:every => 0.4, :max => 1) do
        sleep 4
        state = other.jobs.find(job.id).stats
        :finished
      end

      assert_equal :finished, result
      assert_equal ['ready', 1], [state.state, state.timeouts]
      assert_equal 1, @logged.size
      assert_match(/stopped after its max of 1 seconds/, @logged.first)
    ensure
      other.close if other
    end

    it "should touch nothing once the block has returned or raised" do
      job, = reserve_kept(60)
      threads = Thread.list
      @jobs.keep_alive(:every => 0.1, :max => 60) { sleep 0.25 }
      assert_raises(KeyError) { @jobs.keep_alive(:every => 0.1, :max => 60) { raise KeyError } }

      assert_empty Thread.list - threads
      sent = record_commands
      sleep 0.3
      assert_empty sent
      job.delete
    end

    it "should not wait for the next touch when the block is done" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @jobs.keep_alive(:every => 60, :max => 600) { sleep 0.1 } # time for the thread to wait
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
    end

    it "should send one touch-all for a batch" do
      require_tuber!
      jobs = reserve_kept(60, 3)
      sent = record_commands
      @jobs.keep_alive(:every => 0.2, :max => 60) { sleep 0.5 }
      assert_equal ['touch-all'] * 2, sent
      @beanstalk.connection.delete_batch(jobs.map(&:id))
      assert_empty @beanstalk.connection.touch_held
    end

    it "should not say that jobs a close gave back are lost" do
      reserve_kept(60)
      @beanstalk.close
      @beanstalk.connection.reconnect!
      assert_empty @beanstalk.connection.touch_held
    end

    it "should touch each job on a server without touch-all" do
      jobs = reserve_kept(2, 2)
      refuse = Tuber::UnknownCommandError.new('UNKNOWN_COMMAND', 'touch-all')
      without_touch_all = Module.new do
        define_method(:transmit) do |command, **options|
          raise refuse if command == 'touch-all'

          options.empty? ? super(command) : super(command, **options)
        end
      end
      @beanstalk.connection.singleton_class.prepend(without_touch_all)
      @jobs.keep_alive(:every => 0.5, :max => 60) { sleep 1.2; jobs[0].delete; sleep 1.8 }

      assert_equal ['reserved', 0], [jobs[1].stats.state, jobs[1].stats.timeouts]
      assert_empty @logged
      jobs[1].delete
    end

    it "should say so once when a job is lost, and keep the others" do
      lost, kept = reserve_kept(1).first, nil
      @jobs.keep_alive(:every => 2.2, :max => 60) do
        kept = reserve_kept(60).first
        sleep 5
      end

      assert_equal 1, @logged.size, @logged.inspect
      assert_match(/lost job #{lost.id}, /, @logged.first)
      assert_equal 'reserved', kept.stats.state
      kept.delete
    end

    it "should still say so when the connection drops while it's finding out which" do
      lost = reserve_kept(1).first
      kept = reserve_kept(60).first
      dropped = false
      @beanstalk.connection.singleton_class.prepend(Module.new do
        define_method(:transmit) do |command, **options|
          if command == "touch #{kept.id}" && !dropped
            dropped = true
            raise EOFError
          end
          options.empty? ? super(command) : super(command, **options)
        end
      end)
      @jobs.keep_alive(:every => 2.2, :max => 60) { sleep 5 }

      assert dropped
      assert_equal 1, @logged.size, @logged.inspect
      assert_match(/lost job #{lost.id}, /, @logged.first)
      kept.delete
    end

    it "should not say a job is lost that the caller was told of already" do
      job, = reserve_kept(1)
      taker = Tuber.new(tuber_address)
      taker.tubes.watch!('keep_alive_tube')
      taken = taker.tubes.reserve(5)
      assert_equal job.id, taken.id
      assert_raises(Tuber::NotFoundError) { job.delete }

      @jobs.keep_alive(:every => 0.1, :max => 60) { sleep 0.25 }
      assert_empty @logged
    ensure
      taker.close if taker
    end

    it "should go on after a touch that failed" do
      job, = reserve_kept(2)
      connection = @beanstalk.connection
      touch_held = connection.method(:touch_held)
      tries = 0
      connection.define_singleton_method(:touch_held) do
        tries += 1
        raise Tuber::NotConnected, 'down' if tries == 1

        touch_held.call
      end
      @jobs.keep_alive(:every => 0.5, :max => 60) { sleep 3 }

      assert_operator tries, :>, 2
      assert_equal ['reserved', 0], [job.stats.state, job.stats.timeouts]
      job.delete
    end

    it "should let the block use the client meanwhile" do
      job, = reserve_kept(60)
      @jobs.keep_alive(:every => 0.01, :max => 60) do
        100.times { |i| assert_equal "body #{i}", @jobs.find(@kept_tube.put("body #{i}")[:id]).body }
      end
      assert_empty @logged
      job.delete
    end

    it "should warn on standard error without a logger" do
      Tuber.configuration.logger = nil
      _, err = capture_io { @jobs.keep_alive(:every => 0.1, :max => 0.2) { sleep 0.4 } }
      assert_match(/\A\[tuber\] keep_alive stopped after its max/, err)
    end

    it "should need every and max, and not run the block without them" do
      assert_raises(ArgumentError) { @jobs.keep_alive(:every => 30) { flunk } }
      assert_raises(ArgumentError) { @jobs.keep_alive(:max => 30) { flunk } }
      [0, -1, nil, '30', Float::INFINITY, Float::NAN].each do |seconds|
        assert_raises(ArgumentError) { @jobs.keep_alive(:every => seconds, :max => 60) { flunk } }
        assert_raises(ArgumentError) { @jobs.keep_alive(:every => 1, :max => seconds) { flunk } }
      end
    end

    it "should refuse a max that isn't over every, as when they're swapped" do
      assert_raises(ArgumentError) { @jobs.keep_alive(:every => 3600, :max => 30) { flunk } }
      assert_raises(ArgumentError) { @jobs.keep_alive(:every => 30, :max => 30) { flunk } }
    end

    it "should leave no thread when a Timeout ends the wait for a touch that's stuck" do
      threads = Thread.list
      stuck = Queue.new
      @beanstalk.connection.define_singleton_method(:touch_held) { stuck.pop; [] }
      assert_raises(Timeout::Error) do
        Timeout.timeout(0.5) { @jobs.keep_alive(:every => 0.1, :max => 60) { sleep 0.2 } }
      end
      stuck << true
      sleep 0.2
      assert_empty((Thread.list - threads).select { |t| t.backtrace.to_s.include?('keep_alive') })
    end
  end # keep_alive

  describe "for #register!" do
    before do
      $foo = 0
      @jobs.register('tube', :retry_on => [Timeout::Error]) do |job|
        $foo += 1
      end
    end

    it "should store processor" do
      assert_equal 'tube', @jobs.processors.keys.first
      assert_equal [Timeout::Error], @jobs.processors.values.first[:retry_on]
    end

    it "should store block for 'tube'" do
      @jobs.processors['tube'][:block].call nil
      assert_equal 1, $foo
    end
  end # register!

  describe "for #cancel" do
    before do
      cleanup_tubes!(['tube_cancel'])
      @cancel = @beanstalk.tubes.find('tube_cancel')
    end

    it "should delete a job another client has reserved, which then can't settle it" do
      require_cancel!
      worker = Tuber.new(tuber_address)
      worker.tubes.watch!('tube_cancel')
      @cancel.put 'stuck'
      job = worker.tubes.reserve(1)

      assert_raises(Tuber::NotFoundError) { @jobs.find(job.id).delete }
      assert_equal true, @jobs.cancel(job.id)
      assert_nil @jobs.find(job.id)
      assert_raises(Tuber::NotFoundError) { job.delete }
    ensure
      worker&.close
    end

    it "should be false for a job there's no such job, and take its id as a String" do
      require_cancel!
      id = @cancel.put('gone')[:id]
      assert_kind_of String, id
      assert_equal true, @jobs.cancel(id)
      assert_equal false, @jobs.cancel(id)
    end

    it "should start no cooldown for the job's idp: key" do
      require_cancel!
      first = @cancel.put('keyed', :idp => ['cancel-key', 60])[:id]
      assert_equal true, @jobs.cancel(first)
      second = @cancel.put('keyed', :idp => ['cancel-key', 60])
      refute_equal first, second[:id]
      assert_nil second[:state], "it was a duplicate of the cancelled job"
    end

    it "should no longer hold a job of its own that it cancelled" do
      require_cancel!
      @beanstalk.tubes.watch!('tube_cancel')
      @cancel.put 'own'
      job = @beanstalk.tubes.reserve(1)
      @jobs.cancel(job.id)
      assert_empty @beanstalk.connection.touch_held, "keep_alive would say it lost the job"
    end

    it "should send nothing for an id that isn't one" do
      sent = record_commands
      [-1, nil, '', '1 2', "1\r\nflush-tube tube_cancel", 1.5, '0x1f'].each do |id|
        assert_raises(ArgumentError) { @jobs.cancel(id) }
      end
      assert_empty sent
    end

    it "should not send it again when the connection drops before the answer" do
      require_cancel!
      id = @cancel.put('dropped')[:id]
      # Counted as written to the socket: #transmit sends a command again
      # itself, so a recorder of its calls sees one.
      writes = 0
      dropped = false
      @beanstalk.connection.singleton_class.prepend(Module.new do
        define_method(:_write) do |data, **options|
          writes += 1 if data == "cancel #{id}\r\n"
          super(data, **options)
        end
        define_method(:_read_line) do
          if writes == 1 && !dropped
            dropped = true
            raise EOFError
          end
          super()
        end
      end)
      assert_raises(Tuber::NotConnected, EOFError) { @jobs.cancel(id) }
      assert dropped
      assert_equal 1, writes
      assert_nil @jobs.find(id), "the first one cancelled it"
    end

    it "should raise from a server without it" do
      require_tuber!
      skip "the server has cancel" if (@jobs.cancel(0) rescue nil) == false
      assert_raises(Tuber::UnknownCommandError) { @jobs.cancel(1) }
    end
  end # for #cancel

  describe "for process!" do
    before do
      $foo = []

      @jobs.register('tube_success', :retry_on => [Timeout::Error]) do |job|
        # p job.body
        $foo << job.body
        raise Tuber::AbortProcessingError if job.body =~ /abort/
      end

      @jobs.register('tube_release', :retry_on => [Timeout::Error], :max_retries => 2) do |job|
        $foo << job.body
        raise Timeout::Error
      end

      @jobs.register('tube_buried') do |job|
        $foo << job.body
        raise RuntimeError
      end

      cleanup_tubes!(['tube_success', 'tube_release', 'tube_buried'])

      @beanstalk.tubes.find('tube_success').put("success abort", :pri => 2**31 + 1)
      @beanstalk.tubes.find('tube_success').put("success 2", :pri => 1)
      @beanstalk.tubes.find('tube_release').put("released")
      @beanstalk.tubes.find('tube_buried').put("buried")

      @jobs.process!(:release_delay => 0)
    end

    it "should process all jobs" do
      assert_equal ['success 2', 'released', 'released', 'released', 'buried', 'success abort'], $foo
    end

    it "should clear successful_jobs" do
      assert_equal 0, @beanstalk.tubes.find('tube_success').stats.current_jobs_ready
      assert_equal 1, @beanstalk.tubes.find('tube_success').stats.current_jobs_buried
      assert_equal 0, @beanstalk.tubes.find('tube_success').stats.current_jobs_reserved
    end

    it "should retry release jobs 2 times" do
      assert_equal 2, @beanstalk.tubes.find('tube_release').peek(:buried).stats.releases
    end

    it "should bury unexpected exception" do
      assert_equal 1, @beanstalk.tubes.find('tube_buried').stats.current_jobs_buried
    end
  end # for_process!

  describe "for process! on a hyphenated tube" do
    it "should hand the job to the tube's handler, not bury it" do
      # Job#tube comes from stats-job, which came back as "tube_hyphen_x",
      # so no handler matched and the job was buried.
      cleanup_tubes!(['tube-hyphen-x'])
      handled = []
      @jobs.register('tube-hyphen-x') do |job|
        handled << job.body
        job.delete # settled, so stopping the loop doesn't bury it
        raise Tuber::AbortProcessingError
      end
      @beanstalk.tubes.find('tube-hyphen-x').put 'hyphen'

      Timeout.timeout(5) { @jobs.process!(:reserve_timeout => 1) }

      assert_equal ['hyphen'], handled
      assert_equal 0, @beanstalk.tubes.find('tube-hyphen-x').stats.current_jobs_buried
    ensure
      cleanup_tubes!(['tube-hyphen-x'])
    end
  end # process! on a hyphenated tube

  # What a job the loop buried says it was buried for.
  describe "for process! and the reason for a bury" do
    before do
      require_bury_reasons!
      cleanup_tubes!(['tube_reason'])
      @reason = @beanstalk.tubes.find('tube_reason')
    end

    def buried_for
      @reason.peek(:buried).stats.bury_reason
    end

    it "should be the error the handler raised" do
      @jobs.register('tube_reason') { |_| @jobs.stop!; raise KeyError, "key not found: :id" }
      @reason.put "reason error"
      @jobs.process!
      assert_equal 'KeyError', buried_for
    end

    it "should be the last error once its retries are used up" do
      errors = [Timeout::Error, IOError]
      @jobs.register('tube_reason', :retry_on => [Timeout::Error, IOError], :max_retries => 1) do |_|
        @jobs.stop! if errors.size == 1
        raise errors.shift
      end
      @reason.put "reason retries"
      @jobs.process!(:release_delay => 0)
      assert_equal 'IOError', buried_for
    end

    it "should be AbortProcessingError for the job that stopped the loop" do
      @jobs.register('tube_reason') { |_| raise Tuber::AbortProcessingError }
      @reason.put "reason abort"
      @jobs.process!
      assert_equal 'Tuber::AbortProcessingError', buried_for
    end

    it "should be an error that ends the loop" do
      @jobs.register('tube_reason') { |_| raise NotImplementedError }
      @reason.put "reason not implemented"
      assert_raises(NotImplementedError) { @jobs.process! }
      assert_equal 'NotImplementedError', buried_for
    end

    it "should be the handler's error, not a later one of the loop's" do
      # The loop reserves again after a NotFoundError, still holding the job.
      # With under a second of its ttr left the server answers DEADLINE_SOON,
      # and the loop buries the job for that.
      @jobs.register('tube_reason') do |job|
        raise Tuber::NotFoundError.new('NOT_FOUND', 'peek 1') if job.body == 'first'
        @jobs.stop!
      end
      @reason.put 'first', :ttr => 1
      @reason.put 'last', :delay => 1
      @jobs.process!(:reserve_timeout => 5)
      assert_equal 'Tuber::NotFoundError', buried_for
    end

    it "should be none for a job the loop was left with no error" do
      # And not the error of the job before.
      bodies = []
      @jobs.register('tube_reason', :retry_on => [IOError]) do |job|
        bodies << job.body
        raise IOError if job.body == 'first'
        throw :left
      end
      @reason.put 'first', :pri => 1
      @reason.put 'second', :pri => 2
      catch(:left) { @jobs.process!(:release_delay => 60) }
      assert_equal %w[first second], bodies
      assert_equal 'second', @reason.peek(:buried).body
      assert_nil buried_for
    end
  end # process! and the reason for a bury

  # The commands from the first reserve on: those before it (watch, ignore)
  # are set-up.
  def commands_from_reserve(sent)
    sent.drop_while { |command| command != 'reserve' }
  end

  # Each command is a round trip to the server, so process! should send only
  # the ones it needs. Jobs come without their stats here, as from beanstalkd
  # or an older tuber, so process! asks stats-job for them.
  describe "for process! round trips" do
    before do
      cleanup_tubes!(['tube_trips'])
      @trips = @beanstalk.tubes.find('tube_trips')
      @ids = []
      without_reserve_meta
    end

    it "should send reserve, stats-job and delete for a successful job" do
      @jobs.register('tube_trips') { |job| @ids << job.id; @jobs.stop! }
      @trips.put "trips success"
      sent = record_commands
      @jobs.process!
      id = @ids.first
      assert_equal ['reserve', "stats-job #{id}", "delete #{id}"], commands_from_reserve(sent)
    end

    it "should check stats once before releasing a job for retry" do
      @jobs.register('tube_trips', :retry_on => [Timeout::Error]) do |job|
        @ids << job.id
        @jobs.stop!
        raise Timeout::Error
      end
      @trips.put "trips retry", :pri => 100
      sent = record_commands
      @jobs.process!(:release_delay => 0)
      id = @ids.first
      assert_equal ['reserve', "stats-job #{id}", "stats-job #{id}", "release #{id} 100 0"],
        commands_from_reserve(sent)
      assert_equal 1, @trips.stats.current_jobs_ready
    end

    it "should not check on a job it has just buried" do
      @jobs.register('tube_trips') do |job|
        @ids << job.id
        @jobs.stop!
        raise RuntimeError
      end
      @trips.put "trips bury", :pri => 100
      sent = record_commands
      @jobs.process!
      id = @ids.first
      assert_equal ['reserve', "stats-job #{id}", "stats-job #{id}", *bury_commands(id, 100, 'RuntimeError')],
        commands_from_reserve(sent)
      assert_equal 1, @trips.stats.current_jobs_buried
    end
  end # process! round trips

  # A tuber that sends each job's stats with it saves process! every
  # stats-job: the tube that picks the handler, the count of releases and the
  # pri all come with the job.
  describe "for process! round trips with the job's stats" do
    before do
      require_reserve_meta!
      cleanup_tubes!(['tube_trips'])
      @trips = @beanstalk.tubes.find('tube_trips')
      @ids = []
    end

    it "should send only reserve and delete for a successful job" do
      @jobs.register('tube_trips') { |job| @ids << job.id; @jobs.stop! }
      @trips.put "trips success"
      sent = record_commands
      @jobs.process!
      id = @ids.first
      assert_equal ['reserve', "delete #{id}"], commands_from_reserve(sent)
    end

    it "should release a job for retry without asking for its stats" do
      @jobs.register('tube_trips', :retry_on => [Timeout::Error]) do |job|
        @ids << job.id
        @jobs.stop!
        raise Timeout::Error
      end
      @trips.put "trips retry", :pri => 100
      sent = record_commands
      @jobs.process!(:release_delay => 0)
      id = @ids.first
      assert_equal ['reserve', "release #{id} 100 0"], commands_from_reserve(sent)
      assert_equal 1, @trips.stats.current_jobs_ready
    end

    it "should bury a job without asking for its stats" do
      @jobs.register('tube_trips') do |job|
        @ids << job.id
        @jobs.stop!
        raise RuntimeError
      end
      @trips.put "trips bury", :pri => 100
      sent = record_commands
      @jobs.process!
      id = @ids.first
      assert_equal ['reserve', *bury_commands(id, 100, 'RuntimeError')], commands_from_reserve(sent)
      assert_equal 1, @trips.stats.current_jobs_buried
    end

    # Released for a retry at the pri it was reserved with, the job would
    # lose the raise a duplicate put gave it while the handler ran.
    it "should release a job for retry at the pri a duplicate put raised it to" do
      other = Tuber.new(tuber_address)
      @jobs.register('tube_trips', :retry_on => [Timeout::Error]) do |job|
        @ids << job.id
        other.tubes.find('tube_trips').put "trips keyed", :pri => 10, :idp => 'trips-key'
        @jobs.stop!
        raise Timeout::Error
      end
      @trips.put "trips keyed", :pri => 100, :idp => 'trips-key'
      sent = record_commands
      @jobs.process!(:release_delay => 0)
      id = @ids.first
      assert_equal ['reserve', "stats-job #{id}", "release #{id} 10 0"], commands_from_reserve(sent)
    ensure
      other&.close
    end
  end # process! round trips with the job's stats

  describe "for process! with a job kicked after its retries ran out" do
    it "should give it all its retries again" do
      require_cancel! # releases-since-kick came with cancel, in Tuber 0.34.0
      cleanup_tubes!(['tube_kicked', 'tube_kicked_stop'])
      tries = []
      @jobs.register('tube_kicked', :retry_on => [Timeout::Error], :max_retries => 2) do |job|
        tries << job.id
        raise Timeout::Error
      end
      @jobs.register('tube_kicked_stop') { |job| job.delete; raise Tuber::AbortProcessingError }
      kicked = @beanstalk.tubes.find('tube_kicked')
      stop = @beanstalk.tubes.find('tube_kicked_stop')

      kicked.put 'kicked', :pri => 100
      stop.put 'stop', :pri => 2**31 + 1
      Timeout.timeout(10) { @jobs.process!(:release_delay => 0) }
      assert_equal 3, tries.size
      assert_equal 2, kicked.peek(:buried).stats.releases

      kicked.kick(1)
      stop.put 'stop', :pri => 2**31 + 1
      Timeout.timeout(10) { @jobs.process!(:release_delay => 0) }

      assert_equal 6, tries.size, "it was buried again the first time it failed"
      stats = kicked.peek(:buried).stats
      assert_equal [4, 2], [stats.releases, stats.releases_since_kick]
    end
  end # process! with a job kicked after its retries ran out

  describe "for process! with some of a job's stats" do
    it "should ask stats-job for a release count the server left out" do
      # tuber sends them all; a field missing would have been read as nil.
      cleanup_tubes!(['tube_trips'])
      trips = @beanstalk.tubes.find('tube_trips')
      ids = []
      @jobs.register('tube_trips', :retry_on => [Timeout::Error]) do |job|
        ids << job.id
        @jobs.stop!
        raise Timeout::Error
      end
      Tuber::ReplyBody.stubs(:reserve_fields).returns('tube' => 'tube_trips', 'pri' => 100)
      trips.put "trips some stats", :pri => 100
      sent = record_commands
      @jobs.process!(:release_delay => 0)
      id = ids.first
      assert_equal ['reserve', "stats-job #{id}", "release #{id} 100 0"], commands_from_reserve(sent)
      assert_equal 1, trips.stats.current_jobs_ready
    end

    # A job kicked after it ran out of retries: 3 releases, none since.
    def process_kicked_job(fields)
      require_reserve_meta!
      cleanup_tubes!(['tube_trips'])
      trips = @beanstalk.tubes.find('tube_trips')
      @jobs.register('tube_trips', :retry_on => [Timeout::Error], :max_retries => 3) do |_|
        @jobs.stop!
        raise Timeout::Error
      end
      Tuber::ReplyBody.stubs(:reserve_fields).returns({ 'tube' => 'tube_trips', 'pri' => 100 }.merge(fields))
      trips.put "trips kicked", :pri => 100
      @jobs.process!(:release_delay => 0)
      trips.stats
    end

    it "should count the releases since the job's last kick" do
      stats = process_kicked_job('releases' => 3, 'releases-since-kick' => 0)
      assert_equal [1, 0], [stats.current_jobs_ready, stats.current_jobs_buried]
    end

    it "should count all its releases from a server that doesn't count those since a kick" do
      stats = process_kicked_job('releases' => 3)
      assert_equal [0, 1], [stats.current_jobs_ready, stats.current_jobs_buried]
    end
  end # process! with some of a job's stats

  # A handler may settle its own job: release it for a retry, bury it, or
  # delete it. process! must leave the job as the handler left it.
  describe "for process! with a handler that settles its job" do
    before do
      cleanup_tubes!(['tube_settle'])
      @settle = @beanstalk.tubes.find('tube_settle')
    end

    it "should keep a job the handler released" do
      @jobs.register('tube_settle') { |job| job.release(:delay => 0); @jobs.stop! }
      @settle.put "settle release"
      @jobs.process!
      refute_nil @settle.peek(:ready), "the released job was deleted"
    end

    it "should keep a job the handler released with a delay" do
      @jobs.register('tube_settle') { |job| job.release(:delay => 30); @jobs.stop! }
      @settle.put "settle release delayed"
      @jobs.process!
      refute_nil @settle.peek(:delayed), "the delayed job was deleted"
    end

    it "should keep a job the handler released before raising for a retry" do
      # The loop released the job again for the retry, which raised
      # JobNotReserved, so it reserved again without checking stop?, and
      # blocked until the job came back. Its own connection, so a blocked
      # reserve doesn't hold up teardown.
      worker = Tuber.new(tuber_address)
      jobs = Tuber::Jobs.new(worker)
      jobs.register('tube_settle', :retry_on => [Timeout::Error]) do |job|
        job.release(:delay => 30)
        jobs.stop!
        raise Timeout::Error
      end
      @settle.put "settle release then raise"
      begin
        Timeout.timeout(5) { jobs.process!(:release_delay => 0) }
      ensure
        worker.close
      end
      refute_nil @settle.peek(:delayed), "the job was released again, without its delay"
    end

    it "should keep a job the handler released before raising another error" do
      # Burying it raised JobNotReserved from inside the loop's rescue, out
      # of process!.
      worker = Tuber.new(tuber_address)
      jobs = Tuber::Jobs.new(worker)
      jobs.register('tube_settle') do |job|
        job.release(:delay => 30)
        jobs.stop!
        raise RuntimeError
      end
      @settle.put "settle release then fail"
      begin
        Timeout.timeout(5) { jobs.process! }
      ensure
        worker.close
      end
      refute_nil @settle.peek(:delayed), "the job wasn't left delayed"
    end

    it "should stop after a delete that found its job gone, not reserve again" do
      # The retry after NotFoundError skipped the check of stop?, so the loop
      # blocked in another reserve. The handler deletes the job behind its
      # back, as when its ttr runs out and another worker deletes it.
      # A thread, not Timeout: a loop that swallowed the Timeout::Error would
      # then wait behind its own reserve, and hang the suite.
      worker = Tuber.new(tuber_address)
      jobs = Tuber::Jobs.new(worker)
      jobs.register('tube_settle') do |job|
        worker.connection.transmit("delete #{job.id}")
        jobs.stop!
      end
      @settle.put "settle deleted behind its back"
      loop_thread = Thread.new { jobs.process! }
      stopped = loop_thread.join(5)
      loop_thread.kill unless stopped
      worker.close
      assert stopped, "process! reserved again after stop!"
      assert_equal 0, @settle.stats.current_jobs_ready
    end

    it "should keep a job the handler buried" do
      @jobs.register('tube_settle') { |job| job.bury; @jobs.stop! }
      @settle.put "settle bury"
      @jobs.process!
      refute_nil @settle.peek(:buried), "the buried job was deleted"
    end

    it "should stop without deleting a job the handler deleted" do
      # A loop that never stops is left blocked in reserve. Run it on its own
      # connection, so teardown isn't queued behind that reserve.
      worker = Tuber.new(tuber_address)
      jobs = Tuber::Jobs.new(worker)
      ids = []
      jobs.register('tube_settle') { |job| ids << job.id; job.delete; jobs.stop! }
      @settle.put "settle delete"
      without_reserve_meta(worker) # so the job's tube comes from stats-job
      sent = record_commands(worker)
      begin
        Timeout.timeout(5) { jobs.process! }
      ensure
        worker.close
      end
      id = ids.first
      assert_equal ['reserve', "stats-job #{id}", "delete #{id}"],
        sent.drop_while { |command| command != 'reserve' }
    end
  end # process! with a handler that settles its job
end # Tuber::Jobs
