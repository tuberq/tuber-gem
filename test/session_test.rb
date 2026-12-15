# frozen_string_literal: true

# test/session_test.rb

require File.expand_path('../test_helper', __FILE__)
require File.expand_path('../outage_proxy', __FILE__)
require 'rbconfig'

# An OutageProxy that can also lose a reply: the server gets the command and
# answers, and the connection drops before the client hears.
class ReplyLosingProxy < OutageProxy
  # Loses the reply to the next command that starts with +verb+.
  def lose_reply_to(verb)
    @verb = verb
  end

  private

  def join(client, upstream)
    losing = false
    @copying << Thread.new do
      loop do
        data = client.readpartial(65_536)
        if @verb && data.start_with?(@verb)
          @verb = nil
          losing = true
        end
        upstream.write(data)
      end
    rescue IOError, SystemCallError
      upstream.shutdown rescue nil
    end
    @copying << Thread.new do
      loop do
        data = upstream.readpartial(65_536)
        break if losing
        client.write(data)
      end
    rescue IOError, SystemCallError
      nil
    ensure
      [client, upstream].each { |io| io.shutdown rescue nil }
    end
  end
end

describe 'sessions' do
  # What a command on a dropped connection raises, by how the drop was noticed.
  LOST = [EOFError, Errno::ECONNRESET, Errno::EPIPE].freeze

  before do
    @beanstalk = Tuber.new(tuber_address) # for what other clients see and do
    @tube = @beanstalk.tubes.find('tube_session')
    @tube.clear
    @clients = []
  end

  after do
    @clients.each { |client| client.close rescue nil }
    @proxy.stop if @proxy
  end

  def proxy
    @proxy ||= ReplyLosingProxy.new(tuber_host, tuber_port)
  end

  # A client that connects through the proxy.
  def worker(**options)
    client = Tuber.new("127.0.0.1:#{proxy.port}", **options)
    client.tubes.watch!(@tube.name)
    @clients << client
    client
  end

  # Drops every connection, as a proxy does when it's restarted.
  def restart_proxy
    proxy.stop
    proxy.start
  end

  def state(job)
    @beanstalk.connection.transmit("stats-job #{job.id}")[:body]['state']
  end

  def in_session?(client)
    client.connection.instance_variable_get(:@session)&.joined?
  end

  def eventually(message)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      flunk(message) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
  end

  describe 'for a worker whose connection drops' do
    before { require_sessions! }

    {
      'delete' => ['DELETED', nil],
      'release' => ['RELEASED', 'ready'],
      'bury' => ['BURIED', 'buried'],
      'touch' => ['TOUCHED', 'reserved'],
    }.each do |verb, (reply, after)|
      it "keeps the job, and its #{verb} works" do
        @tube.put 'held'
        job = worker.tubes.reserve(2)
        restart_proxy

        assert_equal 'reserved', state(job)
        assert_equal reply, job.public_send(verb)[:status]
        if after
          assert_equal after, state(job)
        else
          assert_raises(Tuber::NotFoundError) { state(job) }
        end
      end
    end

    it "keeps its batch, for a delete_batch and a touch_all" do
      3.times { |i| @tube.put "batch #{i}" }
      client = worker
      jobs = client.tubes.reserve_batch(3)
      restart_proxy
      assert_equal 3, client.jobs.touch_all
      restart_proxy
      assert_equal({ deleted: 3, not_found: 0 }, client.connection.delete_batch(jobs.map { |job| job.id.to_i }))
    end

    it "keeps it through one drop after another, and a reconnect!" do
      @tube.put 'held'
      client = worker
      job = client.tubes.reserve(2)
      3.times do
        restart_proxy
        assert_equal 'TOUCHED', job.touch[:status]
      end
      client.reconnect!
      assert_equal 'reserved', state(job)
      assert_equal 'DELETED', job.delete[:status]
    end

    it "keeps it when the server is away for longer than the reconnect tries" do
      Tuber.configuration.wait_for_server = false # so that they run out
      @tube.put 'held'
      client = worker
      job = client.tubes.reserve(2)
      client.connection.stubs(:sleep)
      proxy.stop
      assert_raises(Tuber::NotConnected) { job.delete }
      proxy.start
      assert_equal 'DELETED', job.delete[:status]
    ensure
      Tuber.configuration.wait_for_server = true
    end

    it "keeps its con: key, so no other of the key's jobs starts" do
      2.times { |i| @tube.put "con #{i}", :con => 'session-test' }
      job = worker.tubes.reserve(2)
      restart_proxy
      assert_raises(Tuber::TimedOutError) { @tube.reserve(0) }
      job.delete
      @tube.reserve(2).delete
    end

    it "finishes the job in process!" do
      @tube.put 'held'
      client = worker
      done = []
      client.jobs.register(@tube.name) do |job|
        done << job.body
        restart_proxy
        client.jobs.stop!
      end
      client.jobs.process!
      assert_equal ['held'], done
      assert_equal 0, @tube.stats.current_jobs_ready + @tube.stats.current_jobs_buried
    end

    it "waits for a job again, and gets the next" do
      client = worker
      waiting = Thread.new { client.tubes.reserve }
      eventually("no reserve") { @tube.stats.current_waiting == 1 }
      restart_proxy
      @tube.put 'next'
      assert_equal 'next', waiting.value.tap(&:delete).body
    end
  end

  describe 'for a connection that drops during a keep_alive' do
    before do
      @logged = []
      logged = @logged
      logger = Object.new
      logger.define_singleton_method(:warn) { |message| logged << message }
      Tuber.configuration.logger = logger
    end

    after { Tuber.configuration.logger = nil }

    it "keeps the job past its ttr, with nothing from the block to reconnect it" do
      require_sessions!
      @tube.put 'held', :ttr => 2
      client = worker
      job = client.tubes.reserve(2)
      client.jobs.keep_alive(:every => 0.4, :max => 60) do
        sleep 0.6
        restart_proxy
        sleep 3
      end

      assert_equal 'reserved', state(job)
      assert_equal 0, @beanstalk.jobs.find(job.id).stats.timeouts
      assert_empty @logged
      assert_equal 'DELETED', job.delete[:status]
    end

    it "goes on once the server is back, and says which jobs were lost meanwhile" do
      require_sessions!
      @tube.put 'short', :ttr => 1
      @tube.put 'long', :ttr => 60
      client = worker
      short, long = client.tubes.reserve_batch(2, 2).sort_by { |job| job.body == 'short' ? 0 : 1 }
      client.connection.stubs(:sleep) # between its reconnects
      client.jobs.keep_alive(:every => 0.3, :max => 60) do
        proxy.stop
        sleep 2
        proxy.start
        sleep 1
      end

      lost = @logged.grep(/lost/)
      assert_equal 1, lost.size, @logged.inspect
      assert_match(/lost job #{short.id}, /, lost.first)
      assert_equal %w[ready reserved], [state(short), state(long)]
      assert_equal 'DELETED', long.delete[:status]
    end

    it "says the job is lost when there's no session to keep it" do
      @tube.put 'held', :ttr => 60
      client = worker(session: false)
      job = client.tubes.reserve(2)
      client.jobs.keep_alive(:every => 0.2, :max => 60) do
        restart_proxy
        sleep 1
      end

      assert_equal 1, @logged.size, @logged.inspect
      assert_match(/lost job #{job.id}, /, @logged.first)
      assert_equal 'ready', state(job)
    end
  end

  describe 'for a reply that was lost' do
    before { require_sessions! }

    it "puts back a job the client never saw, and keeps the ones it did" do
      2.times { |i| @tube.put "job #{i}" }
      client = worker
      held = client.tubes.reserve(2)
      proxy.lose_reply_to('reserve')
      second = client.tubes.reserve(2)
      assert_equal 'job 1', second.body
      assert_equal 1, second.stats.releases, "it wasn't put back and reserved again"
      assert_equal 0, held.stats.releases
      assert_equal 'DELETED', held.delete[:status]
      second.delete
    end

    it "knows that a delete got in" do
      @tube.put 'held'
      client = worker
      job = client.tubes.reserve(2)
      proxy.lose_reply_to('delete')
      assert_equal 'DELETED', job.delete[:status]
      assert job.settled?
      assert_empty client.connection.touch_held # not a job it lost
      assert_raises(Tuber::NotFoundError) { state(job) }
    end

    it "raises for a kick_buried that may have got in, and doesn't kick twice" do
      3.times { @tube.put 'bad' }
      mine = worker
      3.times { mine.tubes.reserve(2).bury }
      proxy.lose_reply_to('kick-buried')
      assert_raises(*LOST) { mine.tubes[@tube.name].kick_buried(1) }
      assert_equal 2, @tube.stats.current_jobs_buried
    end

    it "raises for a bury or release that may have got in, as without a session" do
      %w[bury release].each do |verb|
        @tube.put 'held'
        job = worker.tubes.reserve(2)
        proxy.lose_reply_to(verb)
        assert_raises(*LOST) { job.public_send(verb) }
        @tube.clear
      end
    end

    it "raises for a delete of a job it lost to its ttr, and leaves the job alone" do
      @tube.put 'lost', :ttr => 1
      job = worker.tubes.reserve(2)
      proxy.stop
      other = @tube.reserve(5) # once the ttr has run out
      proxy.start
      assert_raises(*LOST) { job.delete }
      assert_equal 'DELETED', other.delete[:status]
    end
  end

  describe 'for a client that leaves' do
    before { require_sessions! }

    it "gives its jobs back at once when it's closed" do
      @tube.put 'held'
      client = worker
      job = client.tubes.reserve(2)
      client.close
      eventually("the job wasn't given back") { state(job) == 'ready' }
      client.reconnect!
      assert_equal 'held', client.tubes.reserve(2).tap(&:delete).body
    end

    # A `quit` sent behind a waiting reserve isn't read until there's a job,
    # which then goes to a client that has gone.
    it "is gone at once when it's closed while it waits for a job" do
      client = worker
      waiting = Thread.new { client.tubes.reserve rescue nil }
      eventually("no reserve") { @tube.stats.current_waiting == 1 }
      client.close
      eventually("it's still waiting") { @tube.stats.current_waiting == 0 }
      waiting.join
    end

    it "is gone at once when its process is stopped while it waits for a job" do
      in_a_process('Thread.new { sleep 0.3; Process.kill(:TERM, Process.pid) }; client.tubes.reserve', 'done')
      eventually("it's still waiting") { @tube.stats.current_waiting == 0 }
    end

    # Reserves a job in a process of its own, which then runs +code+.
    def in_a_process(code, done = nil, ttr: 120)
      @tube.put 'held', :ttr => ttr
      script = <<~RUBY
        require 'tuber'
        client = Tuber.new(#{tuber_address.inspect})
        client.tubes.watch!(#{@tube.name.inspect})
        job = client.tubes.reserve(2)
        puts job.id
        $stdout.flush
        #{'job.delete' if done}
        #{code}
      RUBY
      lib = File.expand_path('../../lib', __FILE__)
      IO.popen([RbConfig.ruby, '-I', lib, '-e', script, err: File::NULL], &:read).strip
    end

    { 'ends' => '', 'fails' => 'raise "failed"', 'is told to stop' => 'Process.kill(:TERM, Process.pid); sleep' }.each do |how, code|
      it "gives them back when its process #{how} without closing it" do
        id = in_a_process(code)
        eventually("the job wasn't given back") { @beanstalk.jobs.find(id).stats.state == 'ready' }
      end
    end

    it "leaves them to their ttr when its process is killed" do
      id = in_a_process('Process.kill(:KILL, Process.pid); sleep', ttr: 3)
      eventually("the connection didn't go") { @beanstalk.stats.current_jobs_detached > 0 }
      job = @beanstalk.jobs.find(id)
      assert_equal 'reserved', job.stats.state
      eventually("its ttr didn't run out") { job.stats.state == 'ready' }
      assert_equal 1, job.stats.disconnects
    end

    it "keeps them when a forked child goes, or reconnects" do
      skip "no fork here" unless Process.respond_to?(:fork)
      2.times { |i| @tube.put "job #{i}" }
      client = worker
      job = client.tubes.reserve(2)
      reader, writer = IO.pipe
      [-> { client.close }, -> { client.reconnect!; writer.write(client.tubes.reserve(2).body) }, -> {}].each do |child|
        # exit!, as the suite's at_exit hooks aren't the child's to run.
        pid = fork do
          child.call
          client.connection.instance_variable_get(:@session).quit
          exit!(0)
        end
        Process.wait(pid)
        assert $?.success?
      end
      writer.close
      assert_equal 'job 1', reader.read, "the child wasn't given a job of its own"
      assert_equal 'TOUCHED', job.touch[:status]
      assert_equal 0, job.stats.disconnects
      job.delete
    end
  end

  describe 'for a session with a name' do
    before { require_sessions! }

    it "gives back the jobs of the last client to have it, as lost ones" do
      @tube.put 'held'
      old = worker(session: 'worker-1')
      job = old.tubes.reserve(2)
      old.connection.connection.close # as if it had been killed
      eventually("the connection didn't go") { @beanstalk.stats.current_jobs_detached > 0 }

      again = worker(session: 'worker-1').tubes.reserve(2)
      assert_equal job.id, again.id
      assert_equal 1, again.stats.disconnects
      assert_equal 0, again.stats.releases
      restart_proxy
      assert_equal 'DELETED', again.delete[:status]
    end

    it "keeps its own over a reconnect" do
      @tube.put 'held'
      job = worker(session: :'worker-1').tubes.reserve(2)
      restart_proxy
      assert_equal 'DELETED', job.delete[:status]
      assert_equal 0, @tube.stats.current_jobs_ready
    end

    it "leaves the name to a second client that takes it, and goes on without" do
      @tube.put 'held'
      first = worker(session: 'worker-1')
      job = first.tubes.reserve(2)
      second = worker(session: 'worker-1')
      taken = second.tubes.reserve(2)
      assert_equal job.id, taken.id

      assert_raises(Tuber::NotFoundError) { job.touch } # it isn't the first's now
      @tube.put 'other'
      other = first.tubes.reserve(2)
      assert_equal 'other', other.body
      [[first, other], [second, taken]].each do |client, held|
        client.reconnect!
        assert_equal 'DELETED', held.delete[:status]
      end
    end

    it "raises for a name tuber wouldn't take" do
      ['', 'a b', "a\r\nquit", 'x' * 37, 'é'].each do |name|
        ex = assert_raises(ArgumentError) { Tuber.new(tuber_address, session: name) }
        assert_match(/invalid session/, ex.message)
      end
    end
  end

  describe 'for a client that needs none' do
    it "isn't in one until it reserves" do
      require_sessions!
      client = worker
      client.tubes[@tube.name].put('put')
      refute in_session?(client)
      client.tubes.reserve(2).delete
      assert in_session?(client)
    end

    it "isn't in one when they're turned off, and loses its jobs with its connection" do
      require_sessions!
      without = [worker(session: false)]
      begin
        Tuber.configuration.sessions = false
        without << worker
      ensure
        Tuber.configuration.sessions = true
      end
      without.each do |client|
        @tube.put 'held'
        job = client.tubes.reserve(2)
        refute in_session?(client)
        restart_proxy
        eventually("the job wasn't given back") { state(job) == 'ready' }
        assert_raises(*LOST) { job.delete }
        @tube.clear
      end
    end

    it "works as before on a server that has none" do
      # As beanstalkd and tuber up to 0.30.0 answer, whatever the server here.
      client = worker
      client.connection.singleton_class.prepend(Module.new do
        def _round_trip(command, *rest)
          command.start_with?('session ') ? super("no-#{command}", *rest) : super
        end
        private :_round_trip
      end)
      2.times { |i| @tube.put "job #{i}" }
      job = client.tubes.reserve(2)
      assert_equal 'DELETED', job.delete[:status]
      refute in_session?(client)
      job = client.tubes.reserve(2)
      restart_proxy
      eventually("the job wasn't given back") { state(job) == 'ready' }
      assert_raises(*LOST) { job.delete }
      client.tubes.reserve(2).delete
    end
  end

  it "keeps the ID to itself" do
    client = worker
    session = client.connection.instance_variable_get(:@session)
    assert_match(/\A\h{32}\z/, session.id)
    [session, client, client.connection].each { |object| refute_includes object.inspect, session.id }
  end
end
