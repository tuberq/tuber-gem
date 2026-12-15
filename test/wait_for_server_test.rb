# frozen_string_literal: true

# test/wait_for_server_test.rb

require File.expand_path('../test_helper', __FILE__)
require File.expand_path('../outage_proxy', __FILE__)

describe 'wait_for_server' do
  before do
    @beanstalk = Tuber.new(tuber_address) # for what other clients see and do
    @tube = @beanstalk.tubes.find('tube_wait_for_server')
    @tube.clear
    @proxy = OutageProxy.new(tuber_host, tuber_port)
    @clients = []
    @logged = []
    logged = @logged
    logger = Object.new
    logger.define_singleton_method(:warn) { |message| logged << message }
    Tuber.configuration.logger = logger
    Tuber.configuration.connect_retry_interval = 0.01
  end

  after do
    @clients.each { |client| client.close rescue nil }
    @proxy.stop rescue nil
    Tuber.configuration.logger = nil
    Tuber.configuration.connect_retry_interval = 1
    Tuber.configuration.wait_for_server = true
    Tuber.configuration.on_outage = nil
    Tuber.configuration.outage_after = 30
  end

  # A client that connects through the proxy, and has reserved, so that it's
  # known for a worker's.
  def worker(**options)
    client = Tuber.new("127.0.0.1:#{@proxy.port}", **options)
    client.tubes.watch!(@tube.name)
    assert_raises(Tuber::TimedOutError) { client.tubes.reserve(0) }
    @clients << client
    client
  end

  # Runs the block in a thread, and fails the test, not hangs, if it's stuck.
  def in_thread(&block)
    thread = Thread.new(&block)
    thread.report_on_exception = false
    thread
  end

  def result_of(thread)
    Timeout.timeout(15) { thread.value }
  ensure
    thread.kill
  end

  def eventually(message)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
  end

  # How many connects the client's outage has had fail.
  def attempts(client)
    outage = client.connection.instance_variable_get(:@outage)
    outage ? outage.attempts : 0
  end

  def outlast_the_tries(client)
    eventually("gave up") { attempts(client) > Tuber::Connection::MAX_RETRIES + 1 }
  end

  describe 'for a reserve' do
    it "with no timeout outlasts the reconnect tries, and gets the next job" do
      client = worker
      waiting = in_thread { client.tubes.reserve }
      eventually("no reserve") { @tube.stats.current_waiting == 1 }
      @proxy.stop
      outlast_the_tries(client)
      @tube.put 'next'
      @proxy.start

      assert_equal 'next', result_of(waiting).tap(&:delete).body
    end

    it "waits on a connection that was lost before it" do
      client = worker
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.tubes.reserve(0) }
      waiting = in_thread { client.tubes.reserve }
      outlast_the_tries(client)
      @tube.put 'next'
      @proxy.start

      assert_equal 'next', result_of(waiting).tap(&:delete).body
    end

    it "goes on past connects that are dropped as soon as they're made" do
      # A Docker port forward's, while its container is away. With no tubes to
      # watch or session to join, it's the reserve that finds out.
      client = Tuber.new("127.0.0.1:#{@proxy.port}", session: false)
      @clients << client
      assert_raises(Tuber::TimedOutError) { client.tubes.reserve(0) }
      waiting = in_thread { client.tubes.reserve }
      sleep 0.2
      drops = Tuber::Connection::MAX_RETRIES + 2
      @proxy.stop
      @proxy.drop_next(drops)
      @proxy.start
      eventually("gave up") { @proxy.dropped == drops }
      job = @beanstalk.tubes.find('default').put('next')

      assert_equal job[:id], result_of(waiting).tap(&:delete).id
    end

    it "with a timeout waits that long for a server that's away, then raises" do
      client = worker
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.tubes.reserve(0) }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_raises(Tuber::NotConnected) { client.tubes.reserve(1) }

      assert_in_delta 1, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, 0.4
    end

    it "with a timeout gets a job from a server that's back within it" do
      client = worker
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.tubes.reserve(0) }
      @tube.put 'next'
      waiting = in_thread { client.tubes.reserve(10) }
      outlast_the_tries(client)
      @proxy.start

      assert_equal 'next', result_of(waiting).tap(&:delete).body
    end

    it "with a timeout waits for a batch too" do
      require_tuber!
      client = worker
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.tubes.reserve(0) }
      2.times { |i| @tube.put "batch #{i}" }
      waiting = in_thread { client.tubes.reserve_batch(2, 10) }
      outlast_the_tries(client)
      @proxy.start

      assert_equal 2, result_of(waiting).each(&:delete).size
    end
  end

  describe 'for a job that was done while the server was away' do
    before { require_sessions! }

    %w[delete release bury].each do |verb|
      it "waits to #{verb} it" do
        client = worker
        @tube.put 'held'
        job = client.tubes.reserve(2)
        @proxy.stop
        waiting = in_thread { job.public_send(verb) }
        outlast_the_tries(client)
        @proxy.start

        assert_match(/\A(DELETED|RELEASED|BURIED)\z/, result_of(waiting)[:status])
      end
    end

    it "waits to delete a batch" do
      client = worker
      3.times { |i| @tube.put "batch #{i}" }
      ids = client.tubes.reserve_batch(3).map { |job| job.id.to_i }
      @proxy.stop
      waiting = in_thread { client.connection.delete_batch(ids) }
      outlast_the_tries(client)
      @proxy.start

      assert_equal({ deleted: 3, not_found: 0 }, result_of(waiting))
    end

    it "waits to delete a batch on a connection that was lost before it" do
      client = worker
      2.times { |i| @tube.put "batch #{i}" }
      ids = client.tubes.reserve_batch(2).map { |job| job.id.to_i }
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.connection.transmit('stats') }
      waiting = in_thread { client.connection.delete_batch(ids) }
      outlast_the_tries(client)
      @proxy.start

      assert_equal({ deleted: 2, not_found: 0 }, result_of(waiting))
    end

    it "doesn't run it again" do
      client = worker
      @tube.put 'once'
      ran = []
      client.jobs.register(@tube.name) do |job|
        ran << job.body
        @proxy.stop
        client.jobs.stop!
      end
      working = in_thread { client.jobs.process! }
      outlast_the_tries(client)
      @proxy.start
      result_of(working)

      assert_equal ['once'], ran
      assert_equal 0, @tube.stats.current_jobs_ready + @tube.stats.current_jobs_reserved
    end
  end

  describe 'for what fails fast' do
    def assert_fails_fast(&block)
      Timeout.timeout(5) { assert_raises(Tuber::NotConnected, &block) }
    end

    it "has a put, on a worker's connection as on any other" do
      client = worker
      @proxy.stop
      2.times { assert_fails_fast { client.tubes.find(@tube.name).put('x') } }
    end

    it "has a job the server didn't keep" do
      client = worker(session: false)
      @tube.put 'lost'
      job = client.tubes.reserve(2)
      @proxy.stop
      2.times { assert_fails_fast { job.delete } }
    end

    it "has a new client" do
      port = @proxy.port
      @proxy.stop
      assert_fails_fast { Tuber.new("127.0.0.1:#{port}") }
    end

    it "has everything with wait_for_server off" do
      Tuber.configuration.wait_for_server = false
      client = worker
      @proxy.stop
      assert_fails_fast { client.tubes.reserve }
    end
  end

  describe 'for #close' do
    it "ends the wait from another thread" do
      Tuber.configuration.connect_retry_interval = 30
      client = worker
      waiting = in_thread { client.tubes.reserve }
      eventually("no reserve") { @tube.stats.current_waiting == 1 }
      @proxy.stop
      eventually("no outage") { attempts(client) == 1 }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      client.close

      assert_raises(Tuber::NotConnected) { result_of(waiting) }
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2
    end
  end

  describe 'for an outage' do
    def told
      told = []
      Tuber.configuration.on_outage = ->(outage) { told << [outage.over?, outage.address, outage.error.class, outage] }
      told
    end

    it "logs its start and its end, once each" do
      client = worker
      waiting = in_thread { client.tubes.reserve }
      @proxy.stop
      outlast_the_tries(client)
      @proxy.start
      @tube.put 'next'
      result_of(waiting).delete

      assert_equal 2, @logged.size, @logged.inspect
      assert_match(/can't reach the server at 127.0.0.1:#{@proxy.port} \(Errno::ECONNREFUSED/, @logged[0])
      assert_match(/reached the server at 127.0.0.1:#{@proxy.port} again after \d+\.\d seconds/, @logged[1])
    end

    it "tells on_outage once it has lasted, and again when it's over" do
      Tuber.configuration.outage_after = 0.1
      calls = told
      client = worker
      waiting = in_thread { client.tubes.reserve }
      @proxy.stop
      eventually("not told") { calls.any? }
      sleep 0.3
      assert_equal 1, calls.size
      refute calls[0][0]
      @proxy.start
      @tube.put 'next'
      result_of(waiting).delete

      assert_equal [false, true], calls.map(&:first)
      assert_equal "127.0.0.1:#{@proxy.port}", calls[1][1]
      assert_equal Errno::ECONNREFUSED, calls[1][2]
      assert_same calls[0][3], calls[1][3]
      assert_operator calls[1][3].seconds, :>=, 0.4
      assert_equal calls[1][3].seconds, calls[1][3].seconds
    end

    it "is one outage over a loop of reserves that time out" do
      Tuber.configuration.outage_after = 0.5
      calls = told
      client = worker
      @proxy.stop
      4.times { assert_raises(Tuber::NotConnected, EOFError, Errno::ECONNRESET, Errno::EPIPE) { client.tubes.reserve(1) } }
      @proxy.start
      assert_raises(Tuber::TimedOutError) { client.tubes.reserve(0) }

      assert_equal [false, true], calls.map(&:first)
    end

    it "isn't told to on_outage when it's short, or when a drop is replaced at once" do
      calls = told
      client = worker
      @proxy.stop
      @proxy.start
      assert_raises(Tuber::TimedOutError) { client.tubes.reserve(0) }
      assert_empty @logged
      @proxy.stop
      waiting = in_thread { client.tubes.reserve }
      outlast_the_tries(client)
      @proxy.start
      @tube.put 'next'
      result_of(waiting).delete

      assert_empty calls
    end

    it "is none for a client that doesn't reserve" do
      Tuber.configuration.outage_after = 0
      calls = told
      client = Tuber.new("127.0.0.1:#{@proxy.port}")
      @clients << client
      client.connection.transmit('stats') # so the proxy has accepted it
      @proxy.stop
      assert_raises(Tuber::NotConnected) { client.connection.transmit('stats') }

      assert_empty calls
      assert_empty @logged
    end

    it "goes on when on_outage raises" do
      Tuber.configuration.outage_after = 0
      Tuber.configuration.on_outage = ->(_outage) { raise ArgumentError, 'a bug' }
      client = worker
      waiting = in_thread { client.tubes.reserve }
      @proxy.stop
      outlast_the_tries(client)
      @proxy.start
      @tube.put 'next'

      assert_equal 'next', result_of(waiting).tap(&:delete).body
      assert_equal 2, @logged.grep(/on_outage raised ArgumentError: a bug/).size
    end
  end
end

describe Tuber::Backoff do
  # What it says to wait, with time passing as it would.
  def waits(first, limit, count)
    clock = 0.0
    backoff = Tuber::Backoff.allocate
    backoff.define_singleton_method(:now) { clock }
    backoff.send(:initialize, first, limit)
    Array.new(count) { backoff.next.tap { |wait| clock += wait if wait } }
  end

  it "doubles up to 10 seconds, with no end" do
    assert_equal [1, 2, 4, 8, 10, 10, 10], waits(1, Float::INFINITY, 7)
  end

  it "ends with its limit" do
    assert_equal [1, 2, 2, nil], waits(1, 5, 4)
    assert_equal [nil], waits(1, 0, 1)
  end

  it "keeps a first wait that's longer, and has one when it's 0" do
    assert_equal [30, 30], waits(30, Float::INFINITY, 2)
    assert_equal [0.1, 0.2], waits(0, Float::INFINITY, 2)
  end
end
