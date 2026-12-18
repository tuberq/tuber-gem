# frozen_string_literal: true

ENV["TEST"] = 'true'
require 'rubygems'
require 'coveralls'
Coveralls.wear!
require 'minitest/autorun'
$:.unshift File.expand_path("../../lib")
require 'tuber'
require 'timeout'
begin
  require 'mocha/minitest'
rescue LoadError
  require 'mocha'
end
require 'json'

class MiniTest::Unit::TestCase

  # Address of the server the integration-style tests talk to. Override with
  # TUBER_TEST_ADDRESS when localhost:11300 isn't the server you mean
  # (e.g. TUBER_TEST_ADDRESS=127.0.0.1 when another queue holds the IPv6 port,
  # or 127.0.0.1:11399 for a server built from a branch). The tests of the
  # address defaults still expect a server on localhost:11300. They connect to
  # it and send nothing: it can be another project's, with real jobs in it.
  def tuber_address
    ENV.fetch('TUBER_TEST_ADDRESS', 'localhost')
  end

  # tuber_address's host, for a test that opens its own socket.
  def tuber_host
    tuber_address.split(':').first
  end

  # tuber_address's port, 11300 when it names none.
  def tuber_port
    Integer(tuber_address.split(':')[1] || Tuber::Connection::DEFAULT_PORT)
  end

  # True when the server under test is Tuber rather than stock beanstalkd.
  def tuber_server?
    if $tuber_server.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_server = client.connection.transmit('stats')[:body]['version'].to_s.include?('tuber')
      ensure
        client.close
      end
    end
    $tuber_server
  end

  # Skips the current test unless the server speaks Tuber's extended protocol
  # (reserve-batch, touch-all, flush-buried, ...).
  def require_tuber!
    skip "requires a Tuber server, not stock beanstalkd" unless tuber_server?
  end

  # Skips the current test unless the server runs recurring schedules. A
  # Tuber older than the scheduler answers UNKNOWN_COMMAND to list-schedules.
  def require_schedules!
    require_tuber!
    if $tuber_schedules.nil?
      client = Tuber.new(tuber_address)
      begin
        client.connection.transmit_raw('list-schedules')
        $tuber_schedules = true
      rescue Tuber::UnknownCommandError
        $tuber_schedules = false
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with recurring schedules" unless $tuber_schedules
  end

  # Whether the server holds settings for con: keys (con-set,
  # tuberq/tuber#12). An older tuber, and beanstalkd, answer UNKNOWN_COMMAND
  # to list-cons.
  def tuber_cons?
    if $tuber_cons.nil?
      client = Tuber.new(tuber_address)
      begin
        client.cons.list
        $tuber_cons = true
      rescue Tuber::UnknownCommandError
        $tuber_cons = false
      ensure
        client.close
      end
    end
    $tuber_cons
  end

  # Skips the current test unless the server holds settings for con: keys.
  def require_cons!
    require_tuber!
    skip "requires a Tuber server with con-set" unless tuber_cons?
  end

  # Whether the server has rate: keys. A tuber up to 0.23.0, and beanstalkd,
  # answer UNKNOWN_COMMAND to list-rates.
  def tuber_rates?
    if $tuber_rates.nil?
      client = Tuber.new(tuber_address)
      begin
        client.rates.list
        $tuber_rates = true
      rescue Tuber::UnknownCommandError
        $tuber_rates = false
      ensure
        client.close
      end
    end
    $tuber_rates
  end

  # Skips the current test unless the server has rate: keys.
  def require_rates!
    require_tuber!
    skip "requires a Tuber server with rate: keys" unless tuber_rates?
  end

  # Skips the current test unless the server has list-groups, and with it
  # stats-idp: both came in Tuber 0.23.0. An older one answers
  # UNKNOWN_COMMAND.
  def require_list_groups!
    require_tuber!
    if $tuber_list_groups.nil?
      client = Tuber.new(tuber_address)
      begin
        client.tubes.list_groups
        $tuber_list_groups = true
      rescue Tuber::UnknownCommandError
        $tuber_list_groups = false
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with list-groups and stats-idp" unless $tuber_list_groups
  end

  # Skips the current test unless stats-tube has histograms of how long jobs
  # wait and run, as Tuber's does from 0.25.0.
  def require_tube_times!
    require_tuber!
    if $tuber_tube_times.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_tube_times = client.tubes.find('default').stats.keys.include?('time_ready_within')
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with tube times" unless $tuber_tube_times
  end

  # Whether the server takes a reason with a bury (tuberq/tuber#54), which
  # came with list-jobs and its max-list-jobs in stats. Until
  # ghcr.io/tuberq/tuber:latest has it, the tests that need one run only
  # locally, against a server built from tuber's main.
  def bury_reasons?
    if $tuber_bury_reasons.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_bury_reasons = client.connection.transmit('stats')[:body].key?('max-list-jobs')
      ensure
        client.close
      end
    end
    $tuber_bury_reasons
  end

  # Skips the current test unless the server takes a reason with a bury.
  def require_bury_reasons!
    skip "requires a Tuber server that takes a bury's reason" unless bury_reasons?
  end

  # Whether the server kicks a buried job when a put has its idp: key, and
  # takes before= with a kick-buried. Both came in Tuber 0.32.0, and an older
  # one answers the second BAD_FORMAT.
  def put_kicks_buried?
    if $tuber_put_kicks_buried.nil?
      client = Tuber.new(tuber_address)
      begin
        client.tubes.find('default').kick_buried(0, before: Time.at(0))
        $tuber_put_kicks_buried = true
      rescue Tuber::BadFormatError, Tuber::UnknownCommandError
        $tuber_put_kicks_buried = false
      ensure
        client.close
      end
    end
    $tuber_put_kicks_buried
  end

  # Skips the current test unless the server is Tuber 0.32.0 or later.
  def require_put_kicks_buried!
    require_tuber!
    skip "requires Tuber 0.32.0" unless put_kicks_buried?
  end

  # Skips the current test unless the server takes idp:<key>:until-reserved
  # (tuberq/tuber#63). It came in Tuber 0.33.0, with a duplicate joining its
  # group (tuberq/tuber#68), and an older one answers it BAD_FORMAT.
  def require_until_reserved!
    require_tuber!
    if $tuber_until_reserved.nil?
      client = Tuber.new(tuber_address)
      begin
        tube = client.tubes.find("gemtest.until-reserved.#{rand(1 << 30)}")
        client.jobs.find(tube.put("probe", idp: ["probe", :until_reserved])[:id]).delete
        $tuber_until_reserved = true
      rescue Tuber::BadFormatError
        $tuber_until_reserved = false
      ensure
        client.close
      end
    end
    skip "requires Tuber 0.33.0" unless $tuber_until_reserved
  end

  # Skips the current test unless the server has cancel, and with it
  # releases-since-kick: both came in Tuber 0.34.0, and an older one answers
  # cancel UNKNOWN_COMMAND. There's no job 0, so it cancels nothing.
  def require_cancel!
    require_tuber!
    if $tuber_cancel.nil?
      client = Tuber.new(tuber_address)
      begin
        client.jobs.cancel(0)
        $tuber_cancel = true
      rescue Tuber::UnknownCommandError
        $tuber_cancel = false
      ensure
        client.close
      end
    end
    skip "requires Tuber 0.34.0" unless $tuber_cancel
  end

  # Skips the current test unless stats-group names a group's buried jobs,
  # in buried-jobs. It came in Tuber 0.34.1 with stats' current-groups-stuck,
  # which says so from one stats.
  def require_buried_jobs!
    require_tuber!
    if $tuber_buried_jobs.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_buried_jobs = client.connection.transmit('stats')[:body].key?('current-groups-stuck')
      ensure
        client.close
      end
    end
    skip "requires Tuber 0.34.1" unless $tuber_buried_jobs
  end

  # What a bury with a reason sends: without it as well, to a server that
  # refuses one.
  def bury_commands(id, pri, reason)
    ["bury #{id} #{pri} reason=#{reason}", ("bury #{id} #{pri}" unless bury_reasons?)].compact
  end

  # Skips the current test unless the server takes put-batch, which it says
  # by reporting max-put-batch in stats (tuberq/tuber#5). Until
  # ghcr.io/tuberq/tuber:latest has it, these run only locally, against a
  # server built from that branch.
  def require_put_batch!
    require_tuber!
    if $tuber_put_batch.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_put_batch = !client.connection.batch_limits[:max_put_batch].nil?
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with put-batch" unless $tuber_put_batch
  end

  # Skips the current test unless a put can name its tube, with Tuber 0.32.0's
  # `tube:` tag. It's asked with a put and not by its version, which the gem
  # goes by.
  def require_put_tube!
    require_tuber!
    if $tuber_put_tube.nil?
      client = Tuber.new(tuber_address)
      begin
        id = client.connection.transmit("put 0 0 60 1 tube:gemtest.put-tube\r\nx")[:id]
        client.connection.transmit("delete #{id}")
        $tuber_put_tube = true
      rescue Tuber::BadFormatError
        $tuber_put_tube = false
      ensure
        client.close
      end
    end
    skip "requires a Tuber server whose puts can name their tube" unless $tuber_put_tube
  end

  # Skips the current test unless the server has sessions (tuberq/tuber#53),
  # which it says by counting them in stats. Until
  # ghcr.io/tuberq/tuber:latest has them, these run only locally, against a
  # server built from tuber's main.
  def require_sessions!
    require_tuber!
    if $tuber_sessions.nil?
      client = Tuber.new(tuber_address)
      begin
        $tuber_sessions = client.connection.transmit('stats')[:body].key?('current-sessions')
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with sessions" unless $tuber_sessions
  end

  # Skips the current test unless the server puts each job's stats on its
  # RESERVED line once asked with `reserve-meta on` (tuberq/tuber#11). An
  # older tuber answers UNKNOWN_COMMAND.
  def require_reserve_meta!
    require_tuber!
    if $tuber_reserve_meta.nil?
      client = Tuber.new(tuber_address)
      begin
        client.connection.transmit('reserve-meta on')
        $tuber_reserve_meta = true
      rescue Tuber::UnknownCommandError
        $tuber_reserve_meta = false
      ensure
        client.close
      end
    end
    skip "requires a Tuber server with reserve-meta" unless $tuber_reserve_meta
  end

  # Keeps +client+ from asking for each job's stats on its RESERVED line, so
  # its jobs come without them, as from beanstalkd or an older tuber,
  # whatever the server.
  def without_reserve_meta(client=nil)
    (client || @beanstalk).connection.stubs(:_ask_for_reserve_meta)
  end

  # Makes +client+'s connection see the server's batch limits with
  # +overrides+ applied: reads the real ones, stubs the read, and reconnects
  # so they're read again. Returns the limits it will see.
  #
  # @example
  #   override_batch_limits(@beanstalk, max_put_batch: nil) # put one job at a time
  #
  def override_batch_limits(client, **overrides)
    conn = client.connection
    limits = conn.batch_limits.merge(overrides)
    conn.stubs(:_read_batch_limits).returns(limits)
    conn.reconnect!
    limits
  end

  # Fails the test if +client+ writes anything to its socket while the block
  # runs. The suite's teardown talks to the server, so the check ends with it.
  def assert_sends_nothing(client=nil)
    socket = (client || @beanstalk).connection.connection
    socket.expects(:write).never
    yield
  ensure
    socket.unstub(:write) if socket
  end

  # Records every command the client sends from now on, in order, while still
  # sending it. Returns the array the commands are appended to.
  #
  # @example
  #   sent = record_commands(@beanstalk)
  #   job.delete
  #   sent # => ["delete 12"]
  #
  def record_commands(client=nil)
    client ||= @beanstalk
    sent = []
    recorder = Module.new do
      define_method(:transmit) do |command, **options|
        sent << command
        # Empty **options must not be forwarded: on Ruby 2.7 it arrives as an
        # extra positional {} at the receiver.
        options.empty? ? super(command) : super(command, **options)
      end
    end
    client.connection.singleton_class.prepend(recorder)
    sent
  end

  # Records the first line of everything the client writes to its sockets from
  # now on, those the connection sends by itself included, while still sending
  # it. Returns the array the lines are appended to.
  #
  # @example
  #   lines = record_lines(@beanstalk)
  #   tube.put "a job"
  #   lines # => ["stats", "put 65536 0 120 5 tube:emails"]
  #
  def record_lines(client=nil)
    lines = []
    (client || @beanstalk).connection.singleton_class.prepend(Module.new do
      define_method(:_write) do |data, **options|
        lines << data[/\A[^\r\n]*/]
        options.empty? ? super(data) : super(data, **options)
      end
      private :_write
    end)
    lines
  end

  # Records, each time +conn+ drops its socket, whether the dropping thread
  # held the connection's lock. Returns the array the answers go into.
  #
  # @example
  #   held = record_drops(conn)
  #   ... # something that drops the socket
  #   held # => [true]
  #
  def record_drops(conn)
    mutex = conn.instance_variable_get(:@mutex)
    held = []
    conn.singleton_class.prepend(Module.new do
      define_method(:_drop_socket) { held << mutex.owned?; super() }
      private :_drop_socket
    end)
    held
  end

  # Cleans up all jobs from specific tubes
  #
  # @example
  #   cleanup_tubes!(['foo'], @beanstalk)
  #
  def cleanup_tubes!(tubes, client=nil)
    client ||= @beanstalk
    tubes.each do |name|
      client.tubes.find(name).clear
    end
  end

  # Cleans up all jobs from all tubes known to the connection
  def flush_all(client=nil)
    client ||= @beanstalk

    # Do not continue if it is a mock or the connection has been closed
    return if !client.is_a?(Tuber) || !client.connection.connection

    client.tubes.all.each do |tube|
      tube.clear
    end
  end

  # Run clean up after each test to ensure clean state in all tests. Closes the
  # test's connection first, since the server makes a job it still holds ready
  # again when it goes. Left open, that's whenever Ruby collects it, which can
  # be between a later test's put and its reserve.
  def teardown
    return unless @beanstalk.is_a?(Tuber)

    @beanstalk.close
    client = Tuber.new(tuber_address)
    flush_all(client)
  ensure
    client.close if client
  end
end
