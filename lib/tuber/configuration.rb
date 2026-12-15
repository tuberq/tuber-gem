# frozen_string_literal: true

class Tuber
  class Configuration
    attr_accessor :default_put_delay   # default delay value to put a job
    attr_accessor :default_put_pri     # default priority value to put a job
    attr_accessor :default_put_ttr     # default ttr value to put a job
    attr_accessor :job_parser          # default job_parser to parse job body
    attr_accessor :job_serializer      # default serializer for job body
    attr_accessor :tuber_url           # default server url
    alias_method :beanstalkd_url,  :tuber_url   # compatibility with beaneater configs
    alias_method :beanstalkd_url=, :tuber_url=
    attr_accessor :connect_timeout     # TCP connect timeout in seconds
    attr_accessor :resolv_timeout      # DNS resolve timeout in seconds

    # Seconds to wait for a reply before raising IO::TimeoutError, beyond any
    # wait the command itself asks for: reserve-with-timeout and reserve-batch
    # get their own timeout added on, and a plain reserve has no deadline at
    # all. Needs Ruby >= 3.2 (IO#timeout); older Rubies fall back to
    # SO_RCVTIMEO, which Ruby's non-blocking sockets ignore from 3.0 on.
    attr_accessor :read_timeout

    # Seconds a write may block (the server not reading) before raising
    # IO::TimeoutError. Same Ruby caveat as read_timeout.
    attr_accessor :write_timeout

    # TCP keepalive, on by default. A blocked read waits on the server, so it
    # never learns the server is gone if the server's host vanished without
    # closing the connection: a reboot that takes the network down first, a
    # power cut, a partition. Keepalive probes an idle connection after
    # keepalive_idle seconds, every keepalive_interval seconds, and gives up
    # after keepalive_count unanswered probes, so the read fails (and the
    # connection heals) after about idle + interval * count seconds: 60 with
    # the defaults.
    attr_accessor :keepalive
    attr_accessor :keepalive_idle      # idle seconds before the first probe
    attr_accessor :keepalive_interval  # seconds between probes
    attr_accessor :keepalive_count     # unanswered probes before giving up

    # Whether a client keeps the jobs it has reserved when its connection drops
    # or tuber restarts (its sessions, after Tuber 0.30.0): on by default. They
    # wait for it to reconnect until their ttr runs out, so those of a worker
    # that's killed outright wait that long too, where without a session they
    # go back at once. A worker that exits gives them back either way.
    attr_accessor :sessions

    # Whether a worker waits for a server that's away for as long as it takes,
    # rather than raising Tuber::NotConnected once its reconnect tries are
    # spent: on by default. It's for a connection that reserves jobs, in
    #
    # - a +reserve+ without a timeout. One with a timeout, on a connection
    #   already lost, waits that long for the server before it raises.
    # - a +delete+, +release+ or +bury+ of a job its session holds, which the
    #   server keeps for it meanwhile. Given up on, a finished job would run
    #   again.
    #
    # Its connects start connect_retry_interval apart, and the waits double up
    # to Tuber::Backoff::MAX seconds. Tuber::Connection#close from another
    # thread ends the wait, and the command raises Tuber::NotConnected.
    #
    # Everything else raises as before, a +put+ above all: a web request
    # shouldn't wait for a queue that's down.
    attr_accessor :wait_for_server

    # Called with a Tuber::Outage when a worker's connection hasn't been able to
    # reach the server for outage_after seconds, and again when it has, with
    # its +over?+ true: to report it, say, to an error tracker. It's once each
    # for an outage, however many connects fail, and none for a shorter one.
    # Each connection has its own outage.
    #
    # It's called between two connects, so it shouldn't take long, and mustn't
    # use the client whose connection it is. An error it raises is logged.
    attr_accessor :on_outage
    attr_accessor :outage_after        # seconds without the server before on_outage

    # Where the gem says that a worker's connection can't reach the server,
    # and when it can again, and what Tuber::Jobs#keep_alive has to say of a job
    # it lost, or stopped keeping: anything with a +warn+, such as a Logger or
    # Rails.logger. nil, the default, is Ruby's own +warn+, to standard error.
    attr_accessor :logger

    # How hard a client tries to connect — "how long should this ride out a
    # server restart", in one knob.
    #
    # An established connection has always retried when it notices a dropped
    # socket (Tuber::Connection::MAX_RETRIES attempts), but the *initial*
    # connect got exactly one: a cold start during an outage — a web boot, a
    # fresh Tuber.new, a daemon rebuilding its client after an error — failed
    # where a held connection would have healed.
    #
    # Defaults to that single attempt, so nothing changes until you raise it.
    # Both settings cover the initial connect, #reconnect!, and the reconnect
    # of a connection already established: raising connect_retries lifts its
    # budget along with the others', and connect_retry_interval spaces its
    # attempts. A worker's commands that wait for the server don't count them
    # (see #wait_for_server).
    attr_accessor :connect_retries          # extra connect attempts, 0 = one shot
    attr_accessor :connect_retry_interval   # seconds between connect attempts

    def initialize
      @default_put_delay   = 0
      @default_put_pri     = 65536
      @default_put_ttr     = 120
      @job_parser          = lambda { |body| body }
      @job_serializer      = lambda { |body| body }
      @tuber_url           = nil
      @connect_timeout     = nil
      @resolv_timeout      = nil
      @read_timeout        = nil
      @write_timeout       = nil
      @keepalive           = true
      @keepalive_idle      = 30
      @keepalive_interval  = 10
      @keepalive_count     = 3
      @sessions            = true
      @wait_for_server     = true
      @on_outage           = nil
      @outage_after        = 30
      @logger              = nil
      @connect_retries     = 0
      # Matches Tuber::Connection::DEFAULT_RETRY_INTERVAL, which is not loaded yet.
      @connect_retry_interval = 1
    end

    # Writes a line to #logger, or to standard error without one.
    #
    # @api private
    def log(message)
      message = "[tuber] #{message}"
      logger ? logger.warn(message) : warn(message)
    end
  end # Configuration
end # Tuber