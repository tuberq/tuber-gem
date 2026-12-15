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
      [@key, @key2].each { |key| @cons.set(key, limit: nil) } if $tuber_cons && !@mocked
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
        .returns(status: 'CON_SET', body: { 'limit' => 1 })
    end

    it "sends the limit, nil as -, and the check only when given" do
      expect_con_set("con-set #{@key} limit=4")
      @cons.set(@key, limit: 4)
      expect_con_set("con-set #{@key} limit=-")
      @cons.set(@key, limit: nil)
      expect_con_set("con-set #{@key} limit=8 if-limit=4")
      @cons.set(@key, limit: 8, if_limit: 4)
      expect_con_set("con-set #{@key} limit=4 if-limit=-")
      @cons.set(@key, limit: 4, if_limit: nil)
      expect_con_set("con-set #{@key} limit=4 if-limit=0")
      @cons.set(@key, limit: 4, if_limit: 0)
    end

    it "takes no interval, which is a rate: key's" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @cons.set(@key, limit: 4, interval: 500) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: 4, if_interval: nil) }
        assert_raises(ArgumentError) { @cons.default(@key, limit: 4, interval: 500) }
      end
      assert_empty @client.connection.instance_variable_get(:@key_defaults)
    end

    it "sends a default with a check that the key has none" do
      expect_con_set("con-set #{@key} limit=4 if-limit=-")
      @cons.default(@key, limit: 4)
      expect_con_set("con-set #{@key} limit=0 if-limit=-")
      @cons.default(@key, limit: 0)
    end

    it "refuses, sending and registering nothing, a default that sets nothing" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @cons.default(@key, limit: nil) }
        assert_raises(ArgumentError) { @cons.default("bad key", limit: 1) }
      end
      assert_empty @client.connection.instance_variable_get(:@key_defaults)
    end

    it "keeps the default a refused one would have replaced" do
      expect_con_set("con-set #{@key} limit=4 if-limit=-")
      @cons.default(@key, limit: 4)
      refused = "con-set #{@key} limit=8 if-limit=-"
      @client.connection.expects(:transmit).with(refused)
        .raises(Tuber::UnexpectedResponse.from_status('OUT_OF_MEMORY', refused))

      assert_raises(Tuber::OutOfMemoryError) { @cons.default(@key, limit: 8) }
      assert_equal({ "con:#{@key}" => "con-set #{@key} limit=4 if-limit=-" }, @client.connection.instance_variable_get(:@key_defaults))
    end

    it "keeps a default when another command is refused first" do
      # The transmit healed the socket, and the server refused a replayed watch.
      @client.connection.expects(:transmit)
        .raises(Tuber::UnexpectedResponse.from_status('BAD_FORMAT', 'watch jobs 2'))

      assert_raises(Tuber::BadFormatError) { @cons.default(@key, limit: 4) }
      assert_equal({ "con:#{@key}" => "con-set #{@key} limit=4 if-limit=-" }, @client.connection.instance_variable_get(:@key_defaults))
    end

    it "refuses, sending nothing, a value tuber would refuse" do
      assert_sends_nothing(@client) do
        assert_raises(ArgumentError) { @cons.set("bad key", limit: 1) }
        assert_raises(ArgumentError) { @cons.set("x\r\nflush-tube default", limit: 1) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: -1) }
        assert_raises(ArgumentError) { @cons.set(@key, limit: 2**32) }
        assert_raises(ArgumentError) { @cons.set(@key, if_limit: "1 limit=9", limit: 1) }
      end
    end
  end

  describe "for #set" do
    before { require_cons! }

    it "sets a key's limit, and reports it" do
      result = @cons.set(@key, limit: 4)
      assert_equal [4, true], result.to_a
      assert result.applied?

      stats = @cons.stats(@key)
      assert_equal [@key, 4, true], [stats.key, stats.limit, stats.limit_set]
      assert_includes @cons.list, @key
    end

    it "changes nothing when the check fails, and reports the value to retry from" do
      @cons.set(@key, limit: 4)
      assert @cons.set(@key, limit: 8, if_limit: 4).applied?

      result = @cons.set(@key, limit: 16, if_limit: 4)
      refute result.applied?
      assert_equal 8, result.limit
      assert_equal 8, @cons.stats(@key).limit
    end

    it "sets only what nobody has set, with a nil check" do
      assert @cons.set(@key, limit: 4, if_limit: nil).applied?

      refute @cons.set(@key, limit: 8, if_limit: nil).applied?
      assert_equal 4, @cons.stats(@key).limit
    end

    it "takes 0 as a paused key's limit" do
      assert @cons.set(@key, limit: 0).applied?
      refute @cons.set(@key, limit: 2, if_limit: nil).applied?, "a paused key has a limit set"
      assert @cons.set(@key, limit: 2, if_limit: 0).applied?, "if_limit: 0 expects a paused key"
    end

    it "clears the limit with nil, and a key with none isn't listed" do
      @cons.set(@key, limit: 4)
      assert @cons.set(@key, limit: nil).applied?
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

    it "reports the key's limit on a reserved job" do
      require_reserve_meta!
      tube = @beanstalk.tubes.find(@tube_name)
      tube.put "scrape", con: [@key, 2]
      @beanstalk.tubes.watch!(@tube_name)
      @cons.set(@key, limit: 4)

      job = @beanstalk.tubes.reserve(0)
      assert_equal @key, job.reserve_stats.concurrency_key
      assert_equal 4, job.reserve_stats.concurrency_limit, "the key's limit, not the job's :2"
      assert_equal 4, job.stats.concurrency_limit
    end
  end

  describe "for #default" do
    before do
      require_cons!
      @other = Tuber.new(tuber_address)
    end

    after { @other.close if @other }

    it "sets a key's limit only if it has none" do
      assert_equal [4, true], @cons.default(@key, limit: 4).to_a

      assert_equal [4, false], @cons.default(@key, limit: 8).to_a
    end

    it "puts it back on a reconnect, as after a tuber restart" do
      @cons.default(@key, limit: 4)
      @other.cons.set(@key, limit: nil)

      @beanstalk.connection.reconnect!
      stats = @other.cons.stats(@key)
      assert_equal [4, true], [stats.limit, stats.limit_set]
    end

    it "puts it back before the command that found the connection gone" do
      @cons.default(@key, limit: 4)
      @other.cons.set(@key, limit: nil)
      @beanstalk.connection.connection.expects(:readline).raises(EOFError)

      @beanstalk.tubes.used
      assert_equal 4, @other.cons.stats(@key).limit
    end

    it "leaves a value changed by hand" do
      @cons.default(@key, limit: 4)
      @other.cons.set(@key, limit: 8)

      @beanstalk.connection.reconnect!
      assert_equal 8, @other.cons.stats(@key).limit
    end

    it "sends only the latest default for a key, after the tube state" do
      @beanstalk.tubes.use(@tube_name)
      @cons.default(@key, limit: 8)
      @cons.default(@key, limit: 4)
      sent = record_replays(@beanstalk.connection)

      @beanstalk.connection.reconnect!
      assert_equal ["use #{@tube_name}", "con-set #{@key} limit=4 if-limit=-"], sent
    end

    it "skips a default refused on a reconnect, with a warning, and sends the rest" do
      @cons.default(@key, limit: 4)
      @cons.default(@key2, limit: 2)
      [@key, @key2].each { |key| @other.cons.set(key, limit: nil) }
      refuse_replay(@beanstalk.connection, "con-set #{@key} limit=4 if-limit=-")

      assert_output(nil, /UNKNOWN_COMMAND .*#{Regexp.escape(@key)}'s default wasn't put back/) do
        @beanstalk.connection.reconnect!
      end
      assert_nil @other.cons.stats(@key)
      assert_equal 2, @other.cons.stats(@key2).limit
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

    it "reports a key with jobs and no limit set, its limit from their :N" do
      key = "9#{rand(10**9)}"
      @beanstalk.tubes.find(@tube_name).put "work", con: [key, 3]
      stats = @cons.stats(key)
      assert_equal key, stats.key, "a key of digits stays text"
      assert_equal [3, false, 0, 1], [stats.limit, stats.limit_set, stats.reserved, stats.ready]
    end

    it "counts the key's reserved jobs, under Tuber 0.31.0's name for them or the one after" do
      @mocked = true
      %w[running reserved].each do |name|
        @beanstalk.connection.expects(:transmit).with("stats-con shopify")
          .returns({ status: 'OK', body: { 'key' => 'shopify', name => 3, 'ready' => 2 } })
        stats = @cons.stats("shopify")
        assert_equal [3, 2], [stats.reserved, stats.ready], name
      end
    end

    it "counts a job that's reserved" do
      tube = @beanstalk.tubes.find(@tube_name)
      2.times { tube.put "work", con: [@key, 3] }
      @beanstalk.tubes.watch!(@tube_name)
      job = @beanstalk.tubes.reserve(1)
      stats = @cons.stats(@key)
      assert_equal [1, 1], [stats.reserved, stats.ready]
      job.delete
    end

    it "is nil for a key with no limit set and no jobs" do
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
