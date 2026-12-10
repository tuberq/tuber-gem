# frozen_string_literal: true

# test/rates_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Rates do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @rates = @beanstalk.rates
    # Intervals outlive a test on the server, so each test has a key of its own.
    @key = "gemtest.rate.#{Process.pid}.#{rand(1 << 30)}"
    @tube_name = "gemtest.rates.#{Process.pid}"
  end

  after do
    begin
      if $tuber_rates && !@mocked
        @rates.set(@key, interval: nil)
        @beanstalk.cons.set(@key, limit: nil)
      end
    rescue Tuber::UnexpectedResponse, Tuber::NotConnected
      # the test already failed; don't bury its error under this one
    end
  end

  # Records the commands +conn+ sends on a new socket to put its state back.
  def record_replays(conn)
    sent = []
    conn.singleton_class.prepend(Module.new do
      define_method(:_replay) { |command| sent << command; super(command) }
      private :_replay
    end)
    sent
  end

  # Yields a maker of ActiveSupport::Durations: a stand-in with what the gem
  # reads, #to_f in seconds, where ActiveSupport isn't loaded.
  def with_durations
    unless defined?(ActiveSupport::Duration)
      made = true
      Object.const_set(:ActiveSupport, Module.new)
      ActiveSupport.const_set(:Duration, Class.new do
        def initialize(seconds)
          @seconds = seconds
        end

        def to_f
          @seconds.to_f
        end
      end)
    end
    yield(made ? ->(s) { ActiveSupport::Duration.new(s) } : ->(s) { ActiveSupport::Duration.build(s) })
  ensure
    Object.send(:remove_const, :ActiveSupport) if made
  end

  describe "for what is sent" do
    # A client of its own, since the suite's teardown talks to the server on
    # @beanstalk's. Nothing reaches the server, so there's nothing to clear.
    before do
      @mocked = true
      @client = Tuber.new(tuber_address)
      @rates = @client.rates
    end

    after { @client.close }

    def expect_rate_set(line)
      @client.connection.expects(:transmit).with(line).returns(status: 'RATE_SET', body: { 'interval' => 500 })
    end

    def defaults
      @client.connection.instance_variable_get(:@key_defaults)
    end

    it "sends the interval, nil as -, and the check only when given" do
      expect_rate_set("rate-set #{@key} interval=500")
      @rates.set(@key, interval: 500)
      expect_rate_set("rate-set #{@key} interval=-")
      @rates.set(@key, interval: nil)
      expect_rate_set("rate-set #{@key} interval=1000 if-interval=500")
      @rates.set(@key, interval: 1000, if_interval: 500)
      expect_rate_set("rate-set #{@key} interval=1000 if-interval=-")
      @rates.set(@key, interval: 1000, if_interval: nil)
      expect_rate_set("rate-set #{@key} interval=1000 if-interval=0")
      @rates.set(@key, interval: 1000, if_interval: 0)
    end

    it "takes a Duration in milliseconds" do
      with_durations do |duration|
        expect_rate_set("rate-set #{@key} interval=2000 if-interval=500")
        @rates.set(@key, interval: duration.(2), if_interval: duration.(0.5))
        expect_rate_set("rate-set #{@key} interval=7")
        @rates.set(@key, interval: duration.(0.007))
        assert_sends_nothing(@client) do
          assert_raises(ArgumentError) { @rates.set(@key, interval: duration.(0.0005)) }
        end
      end
    end

    it "keeps a plain number in milliseconds where Numeric has in_milliseconds" do
      skip "Numeric#in_milliseconds is already defined" if 1.respond_to?(:in_milliseconds)
      # As ActiveSupport's core_ext/numeric/time does.
      Numeric.class_eval { def in_milliseconds; self * 1000; end }
      begin
        expect_rate_set("rate-set #{@key} interval=500 if-interval=250")
        @rates.set(@key, interval: 500, if_interval: 250)
      ensure
        Numeric.send(:remove_method, :in_milliseconds)
      end
    end

    it "sends a default with a check that the key has none" do
      expect_rate_set("rate-set #{@key} interval=500 if-interval=-")
      @rates.default(@key, interval: 500)
      assert_equal({ "rate:#{@key}" => "rate-set #{@key} interval=500 if-interval=-" }, defaults)
    end

    it "keeps a rate: key's default apart from the con: key's of the same name" do
      @client.connection.expects(:transmit).with("con-set #{@key} limit=4 if-limit=-")
        .returns(status: 'CON_SET', body: { 'limit' => 4 })
      @client.cons.default(@key, limit: 4)
      expect_rate_set("rate-set #{@key} interval=500 if-interval=-")
      @rates.default(@key, interval: 500)

      assert_equal ["con:#{@key}", "rate:#{@key}"], defaults.keys
    end

    it "forgets a default the server refuses, and keeps the one it would have replaced" do
      refused = "rate-set #{@key} interval=900 if-interval=-"
      2.times do
        @client.connection.expects(:transmit).with(refused)
          .raises(Tuber::UnexpectedResponse.from_status('UNKNOWN_COMMAND', refused))
      end
      assert_raises(Tuber::UnknownCommandError) { @rates.default(@key, interval: 900) }
      assert_empty defaults

      expect_rate_set("rate-set #{@key} interval=500 if-interval=-")
      @rates.default(@key, interval: 500)
      assert_raises(Tuber::UnknownCommandError) { @rates.default(@key, interval: 900) }
      assert_equal({ "rate:#{@key}" => "rate-set #{@key} interval=500 if-interval=-" }, defaults)
    end

    it "refuses, sending and registering nothing, a value tuber would refuse" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @rates.set("bad key", interval: 500) }
        assert_raises(ArgumentError) { @rates.set("x\r\nflush-tube default", interval: 500) }
        assert_raises(ArgumentError) { @rates.set(@key, interval: -1) }
        error = assert_raises(ArgumentError) { @rates.set(@key, interval: 0.5) }
        assert_match(/milliseconds/, error.message)
        assert_raises(ArgumentError) { @rates.set(@key, interval: Float::INFINITY) }
        assert_raises(ArgumentError) { @rates.set(@key, interval: 500, if_interval: true) }
        assert_raises(ArgumentError) { @rates.set(@key, interval: Tuber::Rates::MAX_INTERVAL + 1) }
        assert_raises(ArgumentError) { @rates.set(@key, interval: 500, if_interval: "1 x=2") }
        assert_raises(ArgumentError) { @rates.stats("bad key") }
        assert_raises(ArgumentError) { @rates.default(@key, interval: nil) }
        assert_raises(ArgumentError) { @rates.default(@key, interval: 0) }
      end
      assert_empty defaults
    end

    it "says what to do instead of an interval of 0" do
      assert_sends_nothing(@client) do
        error = assert_raises(ArgumentError) { @rates.set(@key, interval: 0) }
        assert_match(/nil to clear.*pause/, error.message)
      end
    end
  end

  describe "for #set" do
    before { require_rates! }

    it "sets a key's interval, and reports it" do
      result = @rates.set(@key, interval: 500)
      assert_equal [500, true], result.to_a
      assert result.applied?

      stats = @rates.stats(@key)
      assert_equal [@key, 500, 0, 0], [stats.key, stats.interval, stats.interval_left, stats.ready]
      assert_includes @rates.list, @key
    end

    it "changes nothing when the check fails, and reports the value to retry from" do
      @rates.set(@key, interval: 500)
      assert @rates.set(@key, interval: 1000, if_interval: 500).applied?

      result = @rates.set(@key, interval: 2000, if_interval: 500)
      refute result.applied?
      assert_equal 1000, result.interval
      assert_equal 1000, @rates.stats(@key).interval
    end

    it "takes nil and 0 as a check that there's none" do
      assert @rates.set(@key, interval: 500, if_interval: nil).applied?
      refute @rates.set(@key, interval: 900, if_interval: nil).applied?
      refute @rates.set(@key, interval: 900, if_interval: 0).applied?

      @rates.set(@key, interval: nil)
      assert @rates.set(@key, interval: 900, if_interval: 0).applied?
    end

    it "clears with nil, and a key without one isn't listed" do
      @rates.set(@key, interval: 500)

      assert_equal [0, true], @rates.set(@key, interval: nil).to_a
      refute_includes @rates.list, @key
      assert_nil @rates.stats(@key)
    end

    it "spaces the starts of the key's jobs, and of no others" do
      tube = @beanstalk.tubes.find(@tube_name)
      2.times { |i| tube.put "job #{i}", rate: @key }
      tube.put "unpaced"
      @beanstalk.tubes.watch!(@tube_name)
      @rates.set(@key, interval: 300)

      first = @beanstalk.tubes.reserve(0)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_equal "unpaced", @beanstalk.tubes.reserve(0).body
      assert_raises(Tuber::TimedOutError) { @beanstalk.tubes.reserve(0) }
      assert_operator @rates.stats(@key).interval_left, :>, 0

      second = @beanstalk.tubes.reserve(5)
      waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_equal ["job 0", "job 1"], [first.body, second.body]
      assert_operator waited, :>=, 0.25
    end

    it "holds nothing back for a key without one" do
      tube = @beanstalk.tubes.find(@tube_name)
      2.times { |i| tube.put "job #{i}", rate: @key }
      @beanstalk.tubes.watch!(@tube_name)

      assert_equal ["job 0", "job 1"], Array.new(2) { @beanstalk.tubes.reserve(0).body }
    end

    it "goes with a con: key, even one of the same name" do
      tube = @beanstalk.tubes.find(@tube_name)
      2.times { |i| tube.put "job #{i}", rate: @key, con: @key }
      @beanstalk.tubes.watch!(@tube_name)

      first = @beanstalk.tubes.reserve(0)
      assert_raises(Tuber::TimedOutError) { @beanstalk.tubes.reserve(0) } # con:, one at a time
      first.delete
      assert_equal "job 1", @beanstalk.tubes.reserve(0).body
    end
  end

  describe "for a job with a rate: key" do
    before { require_rates! }

    it "is reported with its interval, on a reserve and in stats" do
      @beanstalk.tubes.find(@tube_name).put "scrape", rate: @key
      @beanstalk.tubes.watch!(@tube_name)
      @rates.set(@key, interval: 500)

      job = @beanstalk.tubes.reserve(0)
      assert_equal [@key, 500], [job.reserve_stats.rate_key, job.reserve_stats.rate_interval]
      assert_equal [@key, 500], [job.stats.rate_key, job.stats.rate_interval]
      assert_nil job.stats.concurrency_key
    end

    it "keeps a key that looks like a number as text" do
      key = "9#{rand(10**9)}"
      @beanstalk.tubes.find(@tube_name).put "scrape", rate: key
      @beanstalk.tubes.watch!(@tube_name)

      assert_equal key, @rates.stats(key).key
      job = @beanstalk.tubes.reserve(0)
      assert_equal key, job.reserve_stats.rate_key
      assert_equal key, job.stats.rate_key
    end

    it "can be put by put_batch" do
      @beanstalk.tubes.find(@tube_name).put_batch([["a", { rate: @key }], ["b", { rate: @key }], ["c"]])

      assert_equal 2, @rates.stats(@key).ready
    end
  end

  describe "for #default" do
    before do
      require_rates!
      @other = Tuber.new(tuber_address)
    end

    after { @other.close if @other }

    it "sets a key's interval only if it has none" do
      assert_equal [500, true], @rates.default(@key, interval: 500).to_a
      @other.rates.set(@key, interval: 2000)

      assert_equal [2000, false], @rates.default(@key, interval: 500).to_a
    end

    it "puts it back on a reconnect, before the command that found the connection gone" do
      @rates.default(@key, interval: 500)
      @other.rates.set(@key, interval: nil)
      @beanstalk.connection.connection.expects(:readline).raises(EOFError)

      @beanstalk.tubes.used
      assert_equal 500, @other.rates.stats(@key).interval
    end

    it "leaves a value changed by hand" do
      @rates.default(@key, interval: 500)
      @other.rates.set(@key, interval: 2000)

      @beanstalk.connection.reconnect!
      assert_equal 2000, @other.rates.stats(@key).interval
    end

    it "sends only the latest for a key, with the con: key's of the same name" do
      @beanstalk.cons.default(@key, limit: 4)
      @rates.default(@key, interval: 900)
      @rates.default(@key, interval: 500)
      sent = record_replays(@beanstalk.connection)

      @beanstalk.connection.reconnect!
      assert_equal ["con-set #{@key} limit=4 if-limit=-", "rate-set #{@key} interval=500 if-interval=-"], sent
    end
  end

  describe "for #stats" do
    it "is nil for a key with no interval and no jobs" do
      require_rates!
      assert_nil @rates.stats(@key)
    end
  end

  describe "on a server without rate-set" do
    it "raises UnknownCommandError, and refuses a put with the tag" do
      skip "the server has rate-set" if tuber_rates?
      assert_raises(Tuber::UnknownCommandError) { @rates.set(@key, interval: 500) }
      # beanstalkd reads stats-rate as its own stats, with something after it.
      refusal = tuber_server? ? Tuber::UnknownCommandError : Tuber::BadFormatError
      assert_raises(refusal) { @rates.stats(@key) }
      assert_raises(Tuber::UnknownCommandError) { @rates.list }

      assert_raises(Tuber::UnknownCommandError) { @rates.default(@key, interval: 500) }
      @beanstalk.connection.reconnect!

      # Not queued unpaced: the put fails. On a connection of its own, since
      # beanstalkd then reads the body as a command, and answers that too.
      client = Tuber.new(tuber_address)
      begin
        assert_raises(Tuber::BadFormatError) { client.tubes.find(@tube_name).put("x", rate: @key) }
      ensure
        client.close
      end
    end
  end
end
