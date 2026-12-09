# frozen_string_literal: true

# test/cons_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Cons do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @cons = @beanstalk.cons
    # Settings outlive a test on the server, so each test has keys of its own.
    @key = "gemtest.con.#{Process.pid}.#{rand(1 << 30)}"
    @tube_name = "gemtest.cons.#{Process.pid}"
  end

  after do
    begin
      @cons.set(@key, limit: nil, interval: nil) if $tuber_cons && !@mocked
    rescue Tuber::UnexpectedResponse, Tuber::NotConnected
      # the test already failed; don't bury its error under this one
    end
  end

  # A Duration, as ActiveSupport makes one, without ActiveSupport.
  def duration_of(seconds)
    Object.new.tap { |d| d.define_singleton_method(:in_milliseconds) { seconds * 1000.0 } }
  end

  describe "for what #set sends" do
    # A client of its own, since the suite's teardown talks to the server on
    # @beanstalk's. Nothing reaches the server, so there's nothing to clear.
    before do
      @mocked = true
      @client = Tuber.new(tuber_address)
      @cons = @client.cons
    end

    after { @client.close }

    def expect_con_set(line)
      @client.connection.expects(:transmit).with(line)
        .returns(status: 'CON_SET', body: { 'limit' => 1, 'interval' => 0 })
    end

    it "sends only the fields given, nil as -" do
      expect_con_set("con-set #{@key} limit=4")
      @cons.set(@key, limit: 4)
      expect_con_set("con-set #{@key} interval=-")
      @cons.set(@key, interval: nil)
      expect_con_set("con-set #{@key} limit=- interval=500 if-limit=- if-interval=0")
      @cons.set(@key, limit: nil, interval: 500, if_limit: nil, if_interval: 0)
    end

    it "takes a Duration in milliseconds" do
      expect_con_set("con-set #{@key} interval=2000 if-interval=500")
      @cons.set(@key, interval: duration_of(2), if_interval: duration_of(0.5))
    end

    it "refuses, sending nothing, a set with nothing to set" do
      assert_sends_nothing(@client) do
        error = assert_raises(ArgumentError) { @cons.set(@key) }
        assert_match(/limit: or interval:/, error.message)
        assert_raises(ArgumentError) { @cons.set(@key, if_limit: 1, if_interval: nil) }
      end
    end

    it "refuses, sending nothing, a value tuber would refuse" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @cons.set("bad key", limit: 1) }
        assert_raises(ArgumentError) { @cons.set("x\r\nflush-tube default", limit: 1) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: -1) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: 2**32) }
        assert_raises(ArgumentError) { @cons.set(@key, if_limit: "1 limit=9", limit: 1) }
        assert_raises(ArgumentError) { @cons.set(@key, interval: Tuber::Cons::MAX_INTERVAL + 1) }
        assert_raises(ArgumentError) { @cons.set(@key, interval: -1) }
        error = assert_raises(ArgumentError) { @cons.set(@key, interval: 0.5) }
        assert_match(/milliseconds/, error.message)
        assert_raises(ArgumentError) { @cons.set(@key, interval: duration_of(0.0005)) }
        assert_raises(ArgumentError) { @cons.set(@key, interval: Float::INFINITY) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: 1, if_interval: true) }
      end
    end
  end

  describe "for #set" do
    before { require_cons! }

    it "sets a key's limit and interval, and reports them" do
      result = @cons.set(@key, limit: 4, interval: 500)
      assert_equal [4, 500, true], result.to_a
      assert result.applied?

      stats = @cons.stats(@key)
      assert_equal [@key, 4, true, 500], [stats.key, stats.limit, stats.limit_set, stats.interval]
      assert_includes @cons.list, @key
    end

    it "changes nothing when an if_ check fails, and reports the values to retry from" do
      @cons.set(@key, limit: 4, interval: 500)
      assert @cons.set(@key, interval: 1000, if_interval: 500).applied?

      result = @cons.set(@key, interval: 2000, if_interval: 500)
      refute result.applied?
      assert_equal [4, 1000], [result.limit, result.interval]
      assert_equal 1000, @cons.stats(@key).interval
    end

    it "sets only what nobody has set, with nil checks" do
      assert @cons.set(@key, limit: 4, interval: 500, if_limit: nil, if_interval: nil).applied?
      @cons.set(@key, interval: 2000)

      refute @cons.set(@key, limit: 4, interval: 500, if_limit: nil, if_interval: nil).applied?
      assert_equal [4, 2000], [@cons.stats(@key).limit, @cons.stats(@key).interval]
    end

    it "clears settings with nil, and a key with none isn't listed" do
      @cons.set(@key, limit: 4, interval: 500)
      assert_equal [4, 0], @cons.set(@key, interval: nil).to_a.first(2)
      result = @cons.set(@key, limit: nil)
      assert_equal 0, result.interval
      refute_includes @cons.list, @key
      assert_nil @cons.stats(@key)
    end

    it "pauses the key at limit 0" do
      tube = @beanstalk.tubes.find(@tube_name)
      tube.put "paused", con: @key
      @beanstalk.tubes.watch!(@tube_name)
      @cons.set(@key, limit: 0)
      assert_raises(Tuber::TimedOutError) { @beanstalk.tubes.reserve(0) }

      @cons.set(@key, limit: nil)
      assert_equal "paused", @beanstalk.tubes.reserve(0).body
    end

    it "spaces the starts of the key's jobs by its interval" do
      tube = @beanstalk.tubes.find(@tube_name)
      2.times { |i| tube.put "job #{i}", con: [@key, 2] }
      @beanstalk.tubes.watch!(@tube_name)
      @cons.set(@key, interval: 300)

      first = @beanstalk.tubes.reserve(0)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Tuber::TimedOutError) { @beanstalk.tubes.reserve(0) }
      assert_operator @cons.stats(@key).interval_left, :>, 0

      second = @beanstalk.tubes.reserve(5)
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_equal ["job 0", "job 1"], [first.body, second.body]
      assert_operator waited, :>=, 0.25
    end

    it "reports the key's settings on a reserved job" do
      require_reserve_meta!
      tube = @beanstalk.tubes.find(@tube_name)
      tube.put "scrape", con: [@key, 2]
      @beanstalk.tubes.watch!(@tube_name)
      @cons.set(@key, limit: 4, interval: 500)

      job = @beanstalk.tubes.reserve(0)
      assert_equal @key, job.reserve_stats.concurrency_key
      assert_equal 4, job.reserve_stats.concurrency_limit, "the key's limit, not the job's :2"
      assert_equal 500, job.reserve_stats.concurrency_interval
      assert_equal 500, job.stats.concurrency_interval
    end
  end

  describe "for #stats" do
    before { require_cons! }

    it "reports a key with jobs and no settings, its limit from their :N" do
      key = "9#{rand(10**9)}"
      @beanstalk.tubes.find(@tube_name).put "work", con: [key, 3]
      stats = @cons.stats(key)
      assert_equal key, stats.key, "a key of digits stays text"
      assert_equal [3, false, 0, 0, 1], [stats.limit, stats.limit_set, stats.interval, stats.running, stats.ready]
    end

    it "is nil for a key with no settings and no jobs" do
      assert_nil @cons.stats(@key)
    end
  end

  describe "for #list" do
    before { require_cons! }

    it "lists a key of digits as text" do
      key = "9#{rand(10**9)}"
      begin
        @cons.set(key, limit: 2)
        assert_includes @cons.list, key
      ensure
        @cons.set(key, limit: nil)
      end
    end
  end

  describe "on a server without con-set" do
    it "raises UnknownCommandError" do
      skip "the server has con-set" if tuber_cons?
      assert_raises(Tuber::UnknownCommandError) { @cons.set(@key, limit: 1) }
      assert_raises(Tuber::UnknownCommandError) { @cons.stats(@key) }
      assert_raises(Tuber::UnknownCommandError) { @cons.list }
    end
  end
end
