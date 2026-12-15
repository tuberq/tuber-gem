# frozen_string_literal: true

# test/job_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Job do
  before do
    @beanstalk  = Tuber.new(tuber_address)
    @tube  = @beanstalk.tubes.find 'tube'
  end

  describe "for #bury" do
    before do
      @tube.clear
      @time = Time.now.to_i
      @tube.put "foo bury #{@time}", :pri => 5
    end

    it("should be buried with same pri") do
      job = @tube.reserve
      assert_equal "foo bury #{@time}", job.body
      assert_equal 'reserved', job.stats.state
      job.bury
      assert_equal 'buried', job.stats.state
      assert_equal 5, job.stats.pri
      assert_equal "foo bury #{@time}", @tube.peek(:buried).body
    end

    it("should be released with new pri") do
      job = @tube.reserve
      assert_equal "foo bury #{@time}", job.body
      assert_equal 'reserved', job.stats.state
      job.bury(:pri => 10)
      assert_equal 'buried', job.stats.state
      assert_equal 10, job.stats.pri
      assert_equal "foo bury #{@time}", @tube.peek(:buried).body
    end

    it "should not fetch stats when given a pri" do
      job = @tube.reserve
      sent = record_commands
      job.bury(:pri => 10)
      assert_equal ["bury #{job.id} 10"], sent
    end

    it "should not bury if not reserved" do
      job = @tube.peek(:ready)
      assert_raises(Tuber::JobNotReserved) { job.bury }
    end

    it "should not bury if reserved and deleted" do
      job = @tube.reserve
      job.delete
      assert_equal false, job.reserved
      assert_raises(Tuber::NotFoundError) { job.bury }
    end
  end # bury

  describe "for #bury with a reason" do
    before do
      @tube.clear
      @tube.put "foo bury reason", :pri => 5
    end

    # An exception of +klass+, as if raised.
    def reason_for(klass)
      Tuber::Job.reason(klass.new)
    end

    it "should have the reason in its stats until it's kicked" do
      require_bury_reasons!
      job = @tube.reserve
      job.bury(:reason => 'Net::ReadTimeout')
      assert_equal 'buried', job.stats.state
      assert_equal 5, job.stats.pri
      assert_equal 'Net::ReadTimeout', job.stats.bury_reason
      job.kick
      assert_nil job.stats.bury_reason
    end

    it "should take an exception for its class's name" do
      require_bury_reasons!
      job = @tube.reserve
      job.bury(:reason => KeyError.new("key not found: :id"))
      assert_equal 'KeyError', job.stats.bury_reason
    end

    it "should only take what the server does" do
      require_bury_reasons!
      ['500', ':x', 'x', :exit, KeyError, 'aZ09-+/;.$_():-', 'r' * 200].each do |reason|
        job = @tube.reserve
        sent = record_commands
        job.bury(:reason => reason)
        # One command: the server didn't refuse it.
        assert_equal ["bury #{job.id} 5 reason=#{reason}"], sent
        assert_equal reason.to_s, job.stats.bury_reason
        job.kick
      end
    end

    it "should send nothing for a reason tuber would refuse" do
      job = @tube.reserve
      ['connection timed out', "x\r\ndelete #{job.id}", "x\n", '-x', 'Foo:', ':', '', 'Café', 'r' * 201].each do |reason|
        assert_sends_nothing do
          ex = assert_raises(ArgumentError) { job.bury(:reason => reason) }
          assert_match(/invalid reason/, ex.message)
        end
      end
      assert_equal 'reserved', job.stats.state
      refute job.settled?
    end

    it "should bury without it on a server that refuses one" do
      # As beanstalkd and tuber up to 0.30.0 do, whatever the server here.
      job = @tube.reserve
      @beanstalk.connection.singleton_class.prepend(Module.new do
        def transmit(command, **)
          raise Tuber::BadFormatError.new('BAD_FORMAT', command) if command.include?('reason=')
          super(command)
        end
      end)
      sent = record_commands
      assert_equal 'BURIED', job.bury(:pri => 5, :reason => 'KeyError')[:status]
      assert_equal ["bury #{job.id} 5 reason=KeyError", "bury #{job.id} 5"], sent
      assert job.settled?
      assert_equal 'buried', job.stats.state
    end

    it "should raise for a pri the server refuses, with a reason or not" do
      job = @tube.reserve
      assert_raises(Tuber::BadFormatError) { job.bury(:pri => 'high', :reason => 'KeyError') }
      refute job.settled?
      assert_equal 'reserved', job.stats.state
    end

    it "should have a name for an exception of any class" do
      unnamed = Class.new(KeyError)
      assert_equal 'KeyError', reason_for(unnamed)
      assert_equal 'KeyError', reason_for(Module.new.const_set(:Inner, Class.new(KeyError)))
      assert_equal 'Tuber::NotConnected', reason_for(Tuber::NotConnected)
      assert_equal 'KeyError', reason_for(Class.new(KeyError) { prepend Comparable; include Enumerable })
      named = lambda { |name| Class.new(StandardError) { define_singleton_method(:name) { name } } }
      assert_equal 'Caf_::_rror', reason_for(named.call('Café::Érror'))
      assert_equal 'R' * 200, reason_for(named.call('R' * 201))
      assert_equal 'R' * 198, reason_for(named.call("#{'R' * 198}::Cut"))
      assert_equal 'Symbol', reason_for(named.call(:Symbol))
    end
  end # bury with a reason

  describe "for #release" do
    before do
      @time = Time.now.to_i
      @tube.put "foo release #{@time}", :pri => 5
    end

    it("should be released with same pri") do
      job = @tube.reserve
      assert_equal "foo release #{@time}", job.body
      assert_equal 'reserved', job.stats.state
      job.release
      assert_equal 'ready', job.stats.state
      assert_equal 5, job.stats.pri
      assert_equal 0, job.stats.delay
    end

    it("should be released with new pri") do
      job = @tube.reserve
      assert_equal "foo release #{@time}", job.body
      assert_equal 'reserved', job.stats.state
      job.release :pri => 10, :delay => 2
      assert_equal 'delayed', job.stats.state
      assert_equal 10, job.stats.pri
      assert_equal 2, job.stats.delay
    end

    it "should not fetch stats when given pri and delay" do
      job = @tube.reserve
      sent = record_commands
      job.release :pri => 10, :delay => 0
      assert_equal ["release #{job.id} 10 0"], sent
    end

    it "should fetch stats once when given only a delay" do
      without_reserve_meta
      job = @tube.reserve
      sent = record_commands
      job.release :delay => 0
      assert_equal ["stats-job #{job.id}", "release #{job.id} 5 0"], sent
    end

    it "should not released if not reserved" do
      job = @tube.peek(:ready)
      assert_raises(Tuber::JobNotReserved) { job.release }
    end

    it "should not release if not reserved and buried" do
      job = @tube.reserve
      job.bury
      assert_raises(Tuber::JobNotReserved) { job.release }
    end
  end # release

  describe "for #delete" do
    before do
      @tube.put 'foo'
    end

    it("should deletable") do
      job = @tube.peek(:ready)
      assert_equal 'foo', job.body
      job.delete
      assert_nil @tube.peek(:ready)
    end
  end # delete

  describe "for #touch" do
    before do
      @tube.put 'foo touch', :ttr => 1
    end

    it("should be toucheable") do
      job = @tube.reserve
      assert_equal 'foo touch', job.body
      job.touch
      assert_equal 1, job.stats.reserves
      job.delete
    end

    it "should not touch if not reserved" do
      job = @tube.peek(:ready)
      assert_raises(Tuber::JobNotReserved) { job.touch }
    end

    it "should not touch if not reserved and released" do
      job = @tube.reserve
      job.release
      assert_raises(Tuber::JobNotReserved) { job.touch }
    end

    it "should not touch if reserved and deleted" do
      job = @tube.reserve
      job.delete
      assert_raises(Tuber::NotFoundError) { job.touch }
    end
  end # touch

  describe "for #touch_every" do
    before do
      @tube.put 'foo touch_every', :ttr => 2
      @job = @tube.reserve(2)
    end

    it "should keep a job past its ttr, and return what the block does" do
      sent = record_commands
      assert_equal :worked, @job.touch_every(0.5) { sleep 3; :worked }

      assert_operator sent.count("touch #{@job.id}"), :>=, 4
      assert_equal 0, @job.stats.timeouts
      assert_equal 'reserved', @job.stats.state
      @job.delete
    end

    it "should send no touch once the block is done" do
      @job.touch_every(0.1) { sleep 0.25 }
      sent = record_commands
      sleep 0.3
      assert_empty sent
      @job.delete
    end

    it "should not wait for the next touch when the block is done" do
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @job.touch_every(60) {}
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
      @job.delete
    end

    it "should end the touches and raise what the block raises" do
      assert_raises(KeyError) { @job.touch_every(0.1) { raise KeyError } }
      sent = record_commands
      sleep 0.3
      assert_empty sent
      @job.bury
    end

    it "should leave a job the block settled alone" do
      sent = record_commands
      @job.touch_every(0.1) { @job.delete; sleep 0.4 }
      assert_empty sent.grep(/\Atouch/)
    end

    it "should end the touches once the job is lost, but not the block" do
      sent = record_commands
      @job.expects(:touch).once.raises(Tuber::NotFoundError.new('NOT_FOUND', 'touch'))
      assert_equal :worked, @job.touch_every(0.1) { sleep 0.5; :worked }
      assert_empty sent
    end

    it "should go on after a touch that couldn't reach the server" do
      @job.expects(:touch).at_least(2).raises(Tuber::NotConnected, 'down').then.returns(nil)
      assert_equal :worked, @job.touch_every(0.1) { sleep 0.5; :worked }
    end

    it "should let the block use the client meanwhile" do
      @job.touch_every(0.01) do
        100.times { |i| assert_equal "body #{i}", @beanstalk.jobs.find(@tube.put("body #{i}")[:id]).body }
      end
      @job.delete
    end

    it "should refuse an interval that isn't a number over 0, and not run the block" do
      [0, -1, nil, '30', Float::INFINITY, Float::NAN].each do |seconds|
        assert_raises(ArgumentError) { @job.touch_every(seconds) { flunk } }
      end
      @job.delete
    end

    it "should not run the block for a job that isn't reserved" do
      @job.release
      assert_raises(Tuber::JobNotReserved) { @job.touch_every(1) { flunk } }
    end
  end # touch_every

  describe "for #kick" do
    before do
      @tube.put 'foo touch', :ttr => 1
    end

    it("should be toucheable") do
      job = @tube.reserve
      assert_equal 'foo touch', job.body
      job.bury
      assert_equal 1, @tube.stats.current_jobs_buried
      if @beanstalk.stats.version.to_f > 1.7
        job.kick
        assert_equal 0, @tube.stats.current_jobs_buried
        assert_equal 1, @tube.stats.current_jobs_ready
      end
    end
  end # kick

  describe "for #stats" do
    before do
      @tube.put 'foo'
      @job = @tube.peek(:ready)
    end

    it("should have stats") do
      assert_equal 'tube', @job.stats['tube']
      assert_equal 'ready', @job.stats.state
    end

    it "should return nil for deleted job with no stats" do
      @job.delete
      assert_raises(Tuber::NotFoundError) { @job.stats }
    end
  end # stats

  describe "for #reserved?" do
    before do
      @tube.put 'foo'
      @job = @tube.peek(:ready)
    end

    it("should have stats") do
      assert_equal false, @job.reserved?
      job = @tube.reserve
      assert_equal job.id, @job.id
      assert_equal true, @job.reserved?
      @job.delete
      assert_raises(Tuber::NotFoundError) { @job.reserved? }
    end
  end # reserved?

  describe "for #exists?" do
    before do
      @tube.put 'foo'
      @job = @tube.peek(:ready)
    end

    it("should exists") { assert @job.exists? }

    it "should not exist" do
      @job.delete
      assert !@job.exists?
    end
  end # exists?

  # tuber sends each job's stats with it once the connection has asked,
  # which it does before its first reserve.
  describe "for a job reserved with its stats" do
    before do
      require_reserve_meta!
      @tube.clear
      @tube.put 'with stats', :pri => 5, :ttr => 30
      @job = @tube.reserve
    end

    it "should keep the stats it was reserved with" do
      assert_equal 'tube', @job.reserve_stats.tube
      assert_equal 5, @job.reserve_stats.pri
      assert_equal 1, @job.reserve_stats.reserves
      assert_equal 0, @job.reserve_stats.releases
    end

    it "should have how long it was ready, from a server that sends it" do
      require_tube_times!
      assert_equal 0, @job.reserve_stats.time_ready
    end

    it "should not ask the server for its tube or ttr" do
      sent = record_commands
      assert_equal ['tube', 30], [@job.tube, @job.ttr]
      assert_equal [], sent
    end

    it "should ask the server for its pri and delay, which another holder may have changed" do
      sent = record_commands
      assert_equal [5, 0], [@job.pri, @job.delay]
      assert_equal ["stats-job #{@job.id}"] * 2, sent
    end

    it "should release with the pri and delay it was reserved with, without asking" do
      sent = record_commands
      @job.release
      assert_equal ["release #{@job.id} 5 0"], sent
    end

    it "should bury with the pri it was reserved with, without asking" do
      sent = record_commands
      @job.bury
      assert_equal ["bury #{@job.id} 5"], sent
    end

  end # job reserved with its stats

  # A put with a held job's idp: key is a duplicate, and tuber raises the
  # held job's pri to the put's if that's more urgent. The pri it was
  # reserved with may be out of date, so a release or bury asks.
  describe "for a job reserved with its stats and an idempotency key" do
    before do
      require_reserve_meta!
      @tube.clear
      @tube.put 'keyed', :pri => 100, :idp => 'held-key'
      @job = @tube.reserve
      @other = Tuber.new(tuber_address)
    end

    after { @other.close if @other }

    it "should release with the pri a duplicate put raised it to" do
      @other.tubes.find('tube').put 'keyed', :pri => 10, :idp => 'held-key'
      sent = record_commands
      @job.release
      assert_equal ["stats-job #{@job.id}", "release #{@job.id} 10 0"], sent
      assert_equal 10, @beanstalk.jobs.find(@job.id).stats.pri
    end

    it "should bury with the pri a duplicate put raised it to" do
      @other.tubes.find('tube').put 'keyed', :pri => 10, :idp => 'held-key'
      sent = record_commands
      @job.bury
      assert_equal ["stats-job #{@job.id}", "bury #{@job.id} 10"], sent
      assert_equal 10, @beanstalk.jobs.find(@job.id).stats.pri
    end

    it "should release with a pri given and its delay, without asking" do
      sent = record_commands
      @job.release(:pri => 7)
      assert_equal ["release #{@job.id} 7 0"], sent
    end
  end # job reserved with its stats and an idempotency key

  # A server that left a field out: tuber sends them all, but the gem asks
  # stats-job for one it didn't get, rather than send a command without it.
  describe "for a job reserved with some of its stats" do
    before do
      @tube.clear
      @tube.put 'some stats', :pri => 5
      Tuber::ReplyBody.stubs(:reserve_fields).returns('tube' => 'tube', 'pri' => 5)
      @job = @tube.reserve
    end

    it "should release with the delay from stats-job" do
      sent = record_commands
      @job.release
      assert_equal ["stats-job #{@job.id}", "release #{@job.id} 5 0"], sent
    end

    it "should bury with the pri it was reserved with" do
      sent = record_commands
      @job.bury
      assert_equal ["bury #{@job.id} 5"], sent
    end
  end # job reserved with some of its stats

  describe "for #reserve_stats" do
    it "should be nil for a peeked job" do
      @tube.put 'peeked'
      assert_nil @tube.peek(:ready).reserve_stats
    end

    it "should be nil for a job reserved without them" do
      without_reserve_meta
      @tube.clear
      @tube.put 'plain'
      assert_nil @tube.reserve.reserve_stats
    end
  end # reserve_stats

  describe "for #tube" do
    before do
      @tube.put 'bar'
      @job = @tube.peek(:ready)
    end

    it("should have stats") do
      job = @tube.reserve
      assert_equal @tube.name, job.tube
      job.release
    end
  end # tube

  describe "for #pri" do
    before do
      @tube.put 'bar', :pri => 1
      @job = @tube.peek(:ready)
    end

    it("should return pri") do
      job = @tube.reserve
      assert_equal 1, job.pri
      job.release
    end
  end # pri


  describe "for #ttr" do
    before do
      @tube.put 'bar', :ttr => 5
      @job = @tube.peek(:ready)
    end

    it("should return ttr") do
      job = @tube.reserve
      assert_equal 5, job.ttr
      job.release
    end
  end # ttr

  describe "for #stats" do
    before do
      require_tuber!
      @tube = @beanstalk.tubes.find('stats-as-sent')
      @tube.clear
      # A dedup key outlives its job by its TTL, so each run needs its own.
      @key = "book-4-#{rand(1 << 30)}"
    end

    it "should return the job's keys and tube exactly as they were put" do
      @tube.put 'book', idp: @key, con: '2026-12-09', grp: '12345', aft: 'yes'
      stats = @tube.peek(:ready).stats

      assert_equal 'stats-as-sent', stats.tube
      assert_equal @key, stats.idempotency_key
      assert_equal '2026-12-09', stats.concurrency_key
      assert_equal '12345', stats.group
      assert_equal 'yes', stats.after_group
      assert_kind_of Integer, stats.id
    end

    it "should dedup a put with the idempotency key stats-job reported" do
      # How a job is copied with its keys: read them from stats-job, put
      # again with them. A garbled key didn't dedup against later puts.
      @tube.put 'book', idp: [@key, 60]
      job = @tube.peek(:ready)

      res = @tube.put 'book again', idp: [job.stats.idempotency_key, 60]

      assert_equal job.id, res[:id]
      assert_equal 1, @tube.stats.current_jobs_ready
    end
  end # stats

  describe "for #tube" do
    it "should return a hyphenated tube's name" do
      tube = @beanstalk.tubes.find('job-tube-x')
      tube.clear
      tube.put 'x'
      assert_equal 'job-tube-x', tube.peek(:ready).tube
    end
  end # tube

  describe "for #delay" do
    before do
      @tube.put 'bar', :delay => 5
      @job = @tube.peek(:delayed)
    end

    it("should return delay") do
      assert_equal 5, @job.delay
    end
  end # delay
end # Tuber::Job
