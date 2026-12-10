# frozen_string_literal: true

# test/cons_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Cons do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @cons = @beanstalk.cons
    # Settings outlive a test on the server, so each test has keys of its own.
    @key = "gemtest.con.#{Process.pid}.#{rand(1 << 30)}"
    @key2 = "#{@key}.b"
    @tube_name = "gemtest.cons.#{Process.pid}"
  end

  after do
    begin
      [@key, @key2].each { |key| @cons.set(key, limit: nil, interval: nil) } if $tuber_cons && !@mocked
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

  # Makes +conn+'s replay of +command+ on a new socket answer UNKNOWN_COMMAND,
  # as a server rolled back to a tuber without con-set would.
  def refuse_replay(conn, command)
    conn.singleton_class.prepend(Module.new do
      define_method(:_replay) do |c|
        raise Tuber::UnexpectedResponse.from_status('UNKNOWN_COMMAND', c) if c == command
        super(c)
      end
      private :_replay
    end)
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
      with_durations do |duration|
        expect_con_set("con-set #{@key} interval=2000 if-interval=500")
        @cons.set(@key, interval: duration.(2), if_interval: duration.(0.5))
        assert_equal "7", Tuber::Cons.interval(:interval, duration.(0.007))
        assert_raises(ArgumentError) { Tuber::Cons.interval(:interval, duration.(0.0005)) }
      end
    end

    it "keeps a plain number in milliseconds where Numeric has in_milliseconds" do
      skip "Numeric#in_milliseconds is already defined" if 1.respond_to?(:in_milliseconds)
      # As ActiveSupport's core_ext/numeric/time does.
      Numeric.class_eval { def in_milliseconds; self * 1000; end }
      begin
        expect_con_set("con-set #{@key} interval=500 if-interval=250")
        @cons.set(@key, interval: 500, if_interval: 250)
      ensure
        Numeric.send(:remove_method, :in_milliseconds)
      end
    end

    it "sends a default as a con-set with an if- check for each setting it gives" do
      # One for both would set neither where the server kept one of them.
      expect_con_set("con-set #{@key} limit=4 if-limit=-")
      expect_con_set("con-set #{@key} interval=500 if-interval=-")
      @cons.default(@key, limit: 4, interval: 500)
      expect_con_set("con-set #{@key} interval=2000 if-interval=-")
      @cons.default(@key, interval: 2000)
      expect_con_set("con-set #{@key} limit=0 if-limit=-")
      @cons.default(@key, limit: 0)
    end

    it "refuses, sending and registering nothing, a default that sets nothing" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @cons.default(@key) }
        assert_raises(ArgumentError) { @cons.default(@key, limit: nil, interval: 500) }
        assert_raises(ArgumentError) { @cons.default(@key, limit: 4, interval: nil) }
        assert_raises(ArgumentError) { @cons.default(@key, interval: 0) }
        assert_raises(ArgumentError) { @cons.default("bad key", limit: 1) }
      end
      assert_empty @client.connection.instance_variable_get(:@key_defaults)
    end

    it "keeps the default a refused one would have replaced" do
      expect_con_set("con-set #{@key} limit=4 if-limit=-")
      @cons.default(@key, limit: 4)
      refused = "con-set #{@key} interval=500 if-interval=-"
      @client.connection.expects(:transmit).with(refused)
        .raises(Tuber::UnexpectedResponse.from_status('OUT_OF_MEMORY', refused))

      assert_raises(Tuber::OutOfMemoryError) { @cons.default(@key, interval: 500) }
      assert_equal({ "con:#{@key}" => ["con-set #{@key} limit=4 if-limit=-"] }, @client.connection.instance_variable_get(:@key_defaults))
    end

    it "keeps a default when another command is refused first" do
      # The transmit healed the socket, and the server refused a replayed watch.
      @client.connection.expects(:transmit)
        .raises(Tuber::UnexpectedResponse.from_status('BAD_FORMAT', 'watch jobs 2'))

      assert_raises(Tuber::BadFormatError) { @cons.default(@key, limit: 4) }
      assert_equal({ "con:#{@key}" => ["con-set #{@key} limit=4 if-limit=-"] }, @client.connection.instance_variable_get(:@key_defaults))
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

    it "takes 0 as no interval, and as a paused key's limit" do
      assert @cons.set(@key, limit: 0).applied?
      assert @cons.set(@key, limit: 2, if_limit: 0).applied?, "if_limit: 0 expects a paused key"
      assert @cons.set(@key, interval: 500, if_interval: 0).applied?, "if_interval: 0 expects no interval"
      refute @cons.set(@key, interval: 900, if_interval: 0).applied?
      assert_equal [2, 0, true], @cons.set(@key, interval: 0).to_a, "interval: 0 clears it"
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

  describe "for #default" do
    before do
      require_cons!
      @other = Tuber.new(tuber_address)
    end

    after { @other.close if @other }

    it "sets a key's settings only if it has none" do
      assert_equal [4, 500, true], @cons.default(@key, limit: 4, interval: 500).to_a
      @other.cons.set(@key, interval: 2000)

      assert_equal [4, 2000, false], @cons.default(@key, limit: 8, interval: 500).to_a
    end

    it "puts them back on a reconnect, as after a tuber restart" do
      @cons.default(@key, limit: 4, interval: 500)
      @other.cons.set(@key, limit: nil, interval: nil)

      @beanstalk.connection.reconnect!
      stats = @other.cons.stats(@key)
      assert_equal [4, true, 500], [stats.limit, stats.limit_set, stats.interval]
    end

    it "puts back the interval when the server kept the limit, and the other way round" do
      # A tuber after 0.23.0 with a WAL keeps a limit over a restart, and not
      # an interval. With one check for both, the limit it kept stopped the
      # interval going back, and the key's jobs ran with none.
      @cons.default(@key, limit: 4, interval: 500)
      { interval: nil, limit: nil }.each do |setting, cleared|
        @other.cons.set(@key, setting => cleared)

        @beanstalk.connection.reconnect!
        stats = @other.cons.stats(@key)
        assert_equal [4, true, 500], [stats.limit, stats.limit_set, stats.interval], "after clearing #{setting}"
      end
    end

    it "sets the one the key hasn't got, and isn't applied as a whole" do
      @cons.set(@key, limit: 4)

      assert_equal [4, 500, false], @cons.default(@key, limit: 8, interval: 500).to_a
    end

    it "puts them back before the command that found the connection gone" do
      @cons.default(@key, interval: 500)
      @other.cons.set(@key, interval: nil)
      @beanstalk.connection.connection.expects(:readline).raises(EOFError)

      @beanstalk.tubes.used
      assert_equal 500, @other.cons.stats(@key).interval
    end

    it "leaves a value changed by hand" do
      @cons.default(@key, limit: 4, interval: 500)
      @other.cons.set(@key, interval: 2000)

      @beanstalk.connection.reconnect!
      assert_equal [4, 2000], [@other.cons.stats(@key).limit, @other.cons.stats(@key).interval]
    end

    it "sends only the latest default for a key, after the tube state" do
      @beanstalk.tubes.use(@tube_name)
      @cons.default(@key, limit: 4)
      @cons.default(@key, interval: 500)
      sent = record_replays(@beanstalk.connection)

      @beanstalk.connection.reconnect!
      assert_equal ["use #{@tube_name}", "con-set #{@key} interval=500 if-interval=-"], sent
    end

    it "skips a default refused on a reconnect, with a warning, and sends the rest" do
      @cons.default(@key, limit: 4)
      @cons.default(@key2, interval: 500)
      [@key, @key2].each { |key| @other.cons.set(key, limit: nil, interval: nil) }
      refuse_replay(@beanstalk.connection, "con-set #{@key} limit=4 if-limit=-")

      assert_output(nil, /UNKNOWN_COMMAND .*#{Regexp.escape(@key)}'s settings weren't put back/) do
        @beanstalk.connection.reconnect!
      end
      assert_nil @other.cons.stats(@key)
      assert_equal 500, @other.cons.stats(@key2).interval
    end

    it "raises the error that made a put reconnect, not a refused default's" do
      @cons.default(@key, limit: 4)
      refuse_replay(@beanstalk.connection, "con-set #{@key} limit=4 if-limit=-")
      @beanstalk.connection.connection.expects(:readline).raises(EOFError)

      assert_output(nil, /UNKNOWN_COMMAND/) do
        assert_raises(EOFError) { @beanstalk.connection.transmit("put 0 0 100 4\r\ndata") }
      end
    end

    it "sends none on a connection that registered none" do
      sent = record_replays(@beanstalk.connection)
      @beanstalk.connection.reconnect!
      assert_empty sent.grep(/\Acon-set/)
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
      # beanstalkd reads stats-con as its own stats, with something after it.
      refusal = tuber_server? ? Tuber::UnknownCommandError : Tuber::BadFormatError
      assert_raises(refusal) { @cons.stats(@key) }
      assert_raises(Tuber::UnknownCommandError) { @cons.list }

      assert_raises(Tuber::UnknownCommandError) { @cons.default(@key, limit: 1) }
      assert_empty @beanstalk.connection.instance_variable_get(:@key_defaults), "a refused default is forgotten"
      @beanstalk.connection.reconnect!
    end
  end
end
