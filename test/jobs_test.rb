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

  describe "for process! with touch_every" do
    it "should keep a job whose handler outlasts its ttr" do
      cleanup_tubes!(['tube_touched'])
      @jobs.register('tube_touched') do |job|
        sleep 3 if job.body == 'slow'
        raise Tuber::AbortProcessingError if job.body == 'stop'
      end
      tube = @beanstalk.tubes.find('tube_touched')
      slow = tube.put('slow', :ttr => 2, :pri => 1)[:id]
      tube.put('stop', :pri => 2)
      sent = record_commands

      Timeout.timeout(10) { @jobs.process!(:touch_every => 0.5) }

      assert_includes sent, "touch #{slow}"
      assert_includes sent, "delete #{slow}"
      assert_nil @jobs.find(slow)
    end

    it "should refuse an interval that isn't a number over 0 before reserving a job" do
      @jobs.register('tube_touched') { |_| flunk }
      @beanstalk.tubes.find('tube_touched').put('foo')
      assert_raises(ArgumentError) { @jobs.process!(:touch_every => 0) }
      assert_equal 1, @beanstalk.tubes.find('tube_touched').stats.current_jobs_ready
    end
  end # process! with touch_every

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
