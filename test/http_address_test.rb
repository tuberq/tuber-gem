# frozen_string_literal: true

# test/http_address_test.rb

require File.expand_path('../test_helper', __FILE__)
require File.expand_path('../outage_proxy', __FILE__)

describe Tuber::HttpAddress do
  it "has a port and a path whether or not they're given" do
    {
      'http://q.example.com'      => ['q.example.com', 'http://q.example.com:80/tuber'],
      'http://q.example.com/'     => ['q.example.com', 'http://q.example.com:80/tuber'],
      'https://q.example.com'     => ['q.example.com', 'https://q.example.com:443/tuber'],
      'http://tuber_queue:8080'   => ['tuber_queue', 'http://tuber_queue:8080/tuber'],
      'https://q/client1/tuber?a' => ['q', 'https://q:443/client1/tuber?a'],
      'http://[::1]'              => ['::1', 'http://[::1]:80/tuber'],
      'http://[::1]:8080/a'       => ['::1', 'http://[::1]:8080/a'],
      # The path's, not a user's: a proxy may route on it.
      'http://q/a@b/tuber'        => ['q', 'http://q:80/a@b/tuber'],
    }.each do |given, (host, url)|
      address = Tuber::HttpAddress.new(given)
      assert_equal [host, url], [address.host, address.to_s]
      assert_equal given.start_with?('https'), address.tls?
    end
  end

  it "refuses one that can't work" do
    ['http://', 'http:///tuber', 'http://:8080', 'http://q:', 'http://q:0', 'http://q:65536',
     'http://q:http', 'http://::1', 'http://user:secret@q', 'http://@q', 'http://user@q/a@b',
     'http://q?tube=a', 'http://q#a',
     'http://q/a#b', 'http://q/a b', "http://q/a\r\nX-Evil: 1", "http://q\n", "https://q\u{e9}"].each do |given|
      err = assert_raises(ArgumentError, given) { Tuber::HttpAddress.new(given) }
      assert_match(/\Aexpected http|\Aa user or password/, err.message, given)
    end
  end
end

describe 'Tuber::Connection over HTTP' do
  before do
    Tuber.configure do |config|
      config.connect_retries        = 2
      config.connect_retry_interval = 0.01
    end
  end

  after do
    Tuber.configure do |config|
      config.connect_retries        = 0
      config.connect_retry_interval = Tuber::Connection::DEFAULT_RETRY_INTERVAL
      config.read_timeout           = nil
    end
    @beanstalk.close if @beanstalk # before the proxy goes; teardown clears its tubes
    @proxy.stop if @proxy
  end

  def start_proxy(tls: false, **options)
    @proxy = HttpOutageProxy.new(tuber_host, tuber_port, tls: tls, **options)
    "#{tls ? 'https' : 'http'}://localhost:#{@proxy.port}"
  end

  # Waits until a connection that's been closed can be seen to be.
  def wait_for_close(client)
    assert IO.select([client.connection.connection.to_io], nil, nil, 2), "the connection wasn't closed"
  end

  def refusal(address)
    assert_raises(Tuber::NotConnected) { Tuber.new(address) }
  end

  [false, true].each do |tls|
    describe "to an #{tls ? 'https' : 'http'}:// address" do
      before { @address = start_proxy(tls: tls) }

      it "puts and reserves, as over TCP" do
        @beanstalk = Tuber.new(@address)
        conn = @beanstalk.connection

        assert_kind_of tls ? Tuber::TlsSocket : TCPSocket, conn.connection
        assert_equal [@address, 'localhost', @proxy.port], [conn.address, conn.host, conn.port]
        assert_equal %(#<Tuber::Connection address="#{@address}">), conn.to_s
        assert conn.connection.getsockopt(Socket::SOL_SOCKET, Socket::SO_KEEPALIVE).bool

        bodies = ["a\r\nb", "\x00\xff".b, 'x' * 60_000]
        bodies.each { |body| @beanstalk.tubes['http-test'].put(body) }
        @beanstalk.tubes.watch!('http-test')
        assert_equal bodies, Array.new(3) { @beanstalk.tubes.reserve(1).tap(&:delete).body }
        assert_equal 3, @beanstalk.tubes['http-test'].put_batch([['a'], ['b'], ['c']]).size
      end

      it "asks to upgrade to tuber" do
        @beanstalk = Tuber.new(@address)
        assert_equal ["GET /tuber HTTP/1.1\r\nHost: localhost:#{@proxy.port}\r\nConnection: Upgrade\r\n" \
                      "Upgrade: tuber\r\nUser-Agent: tuber-ruby/#{Tuber::VERSION}\r\n\r\n"], @proxy.requests
      end

      it "leaves what arrives right behind the switch to the protocol" do
        @proxy.answer_next("#{HttpOutageProxy::SWITCH}USING early\r\n")
        @beanstalk = Tuber.new(@address)
        assert_equal 'early', @beanstalk.connection.transmit('use orders')[:id]
      end

      it "rides out a restart, and puts its tubes back" do
        @beanstalk = Tuber.new(@address)
        @beanstalk.tubes.watch!('http-test')
        @proxy.stop
        wait_for_close(@beanstalk)

        tries = 0
        @beanstalk.connection.stubs(:sleep).with do
          tries += 1
          @proxy.start if tries == 1
          @proxy.answer_next("HTTP/1.1 503 Service Unavailable\r\n\r\n") if tries == 1
          true
        end

        assert_equal ['http-test'], @beanstalk.connection.transmit('list-tubes-watched')[:body]
        assert_equal 2, tries, "expected a try for the refused connect, and one for the 503"
      end

      it "doesn't send a put again when its connection is lost, and says so as over TCP" do
        @beanstalk = Tuber.new(@address)
        @beanstalk.connection.batch_limits
        @proxy.stop
        wait_for_close(@beanstalk)
        @proxy.start

        err = assert_raises(EOFError, Errno::ECONNRESET, Errno::EPIPE) do
          @beanstalk.tubes['default'].put_batch([['a job']])
        end
        assert_kind_of Tuber::PutBatchFailure, err
        assert_equal 'OK', @beanstalk.connection.transmit('stats')[:status], "expected it to have reconnected"
      end

      it "closes while another thread waits on a reserve" do
        @beanstalk = Tuber.new(@address)
        @beanstalk.tubes.watch!('http-test')
        waiting = Thread.new { @beanstalk.tubes.reserve rescue $!.class }
        sleep 0.2
        @beanstalk.close
        assert waiting.join(5), "the reserve is still waiting"
        assert_includes [Tuber::NotConnected, IOError], waiting.value
      end

      it "gives up on a proxy that doesn't answer" do
        limit = Tuber::Connection.send(:remove_const, :UPGRADE_TIMEOUT)
        Tuber::Connection.const_set(:UPGRADE_TIMEOUT, 0.1)
        silent = TCPServer.new('127.0.0.1', 0)

        err = refusal("#{@address[/\w+/]}://127.0.0.1:#{silent.addr[1]}")
        assert_kind_of Errno::ETIMEDOUT, err.cause
      ensure
        silent.close
        Tuber::Connection.send(:remove_const, :UPGRADE_TIMEOUT)
        Tuber::Connection.const_set(:UPGRADE_TIMEOUT, limit)
      end

      it "keeps to read_timeout" do
        skip "needs IO#timeout, and over TLS openssl 3.3" unless
          (tls ? OpenSSL::SSL::SSLSocket : IO).method_defined?(:timeout=)
        Tuber.configure { |config| config.read_timeout = 0.2 }
        @proxy.answer_next(HttpOutageProxy::SWITCH)
        @beanstalk = Tuber.new(@address)
        @beanstalk.connection.connection.stubs(:write) # so the server has nothing to answer

        assert_raises(IO::TimeoutError) { @beanstalk.connection.transmit('delete 1') }
      end
    end
  end

  it "asks for the address's path in place of /tuber" do
    @beanstalk = Tuber.new("#{start_proxy}/client1/tuber")
    assert @proxy.requests.first.start_with?("GET /client1/tuber HTTP/1.1\r\n")
  end

  it "takes the switch whatever its case, and in a list" do
    address = start_proxy
    @proxy.answer_next("HTTP/1.1 101 OK\nupgrade: h2c, Tuber\n\n")
    @beanstalk = Tuber.new(address)
    assert_equal 'OK', @beanstalk.connection.transmit('stats')[:status]
  end

  # Each answer, how often it's tried with connect_retries at 2, and what the
  # error has to say.
  {
    "400 Bad Request"                                      => [3, /give it as https/],
    "401 Unauthorized"                                     => [1, /wants a credential/],
    "403 Forbidden"                                        => [1, /"403 Forbidden"/],
    "404 Not Found"                                        => [3, %r{/queues/tuber}],
    "426 Upgrade Required\r\nUpgrade: tuber"               => [3, /proxy in front/],
    "502 Bad Gateway"                                      => [3, /can't reach tuber/],
    "503 Service Unavailable\r\nRetry-After: 1"            => [3, /starting or stopping/],
    "200 OK"                                               => [3, /something other than tuber/],
    "308 Permanent Redirect\r\nLocation: https://q/tuber"  => [3, %r{to "https://q/tuber"}],
    "101 Switching Protocols\r\nUpgrade: websocket"        => [3, /"websocket", not tuber/],
    "500 \e[2J\xff"                                        => [3, /"500 \\e\[2J\\xFF"/],
  }.each do |answer, (tries, says)|
    it "tries #{tries} times, then says why, when the answer is #{answer.lines.first.chomp.inspect}" do
      address = start_proxy
      @proxy.answer_next(*["HTTP/1.1 #{answer}\r\n\r\n"] * tries)

      err = refusal(address)

      assert_equal tries, @proxy.requests.size
      assert err.message.start_with?("Connection to beanstalk '#{address}/tuber' is closed!"), err.message
      assert_match says, err.message
      assert_kind_of Tuber::NotUpgraded, err.cause
      assert_equal answer.to_i, err.cause.status
    end
  end

  it "says how to give the queue's port when that's what it is" do
    err = refusal("http://#{tuber_host}:#{tuber_port}")
    assert_includes err.message, "give it as #{tuber_host}:#{tuber_port}"
    assert_nil err.cause.status
  end

  it "doesn't repeat a password in the address" do
    err = refusal('https://user:p/w@q.example.com')
    assert_includes err.message, "'https://...@q.example.com'"
    refute_match(%r{user|p/w}, err.message.sub('a user or password', ''))
  end

  it "offers only HTTP/1.1 over TLS, as HTTP/2 has no upgrade" do
    @beanstalk = Tuber.new(start_proxy(tls: true))
    assert_equal ['http/1.1'], @proxy.offered
  end

  it "refuses a certificate that's another host's, name or address, without trying again" do
    address = start_proxy(tls: true)
    ['other.example.com', '10.9.9.9'].each do |host|
      connects = 0
      socket = TCPSocket.new('127.0.0.1', @proxy.port)
      TCPSocket.stubs(:new).with { |*| connects += 1 }.returns(socket)
      err = refusal(address.sub('localhost', host))
      assert_kind_of OpenSSL::SSL::SSLError, err.cause
      assert_equal 1, connects
      TCPSocket.unstub(:new)
    end
    assert_empty @proxy.requests, "nothing is sent to a server that isn't the one asked for"
  end

  it "refuses a certificate nobody vouches for, without trying again" do
    address = start_proxy(tls: true, certificate: HttpOutageProxy.make_certificate)
    connects = 0
    socket = TCPSocket.new('127.0.0.1', @proxy.port)
    TCPSocket.stubs(:new).with { |*| connects += 1 }.returns(socket)

    err = refusal(address)

    assert_match(/certificate verify failed/, err.message)
    assert_kind_of OpenSSL::SSL::SSLError, err.cause
    assert_equal 1, connects
  end

  it "tries again when TLS doesn't start, as while a proxy does" do
    # Answers as tuber's own HTTP port does, which has no TLS.
    server = TCPServer.new('127.0.0.1', 0)
    connects = 0
    answering = Thread.new do
      loop do
        client = server.accept
        connects += 1
        client.readpartial(4096)
        client.write("HTTP/1.1 400 Bad Request\r\n\r\n")
        client.close
      end
    rescue IOError
      nil # closed below
    end

    err = refusal("https://127.0.0.1:#{server.addr[1]}")

    assert_includes err.message, "tuber has no TLS of its own"
    assert_equal 3, connects
  ensure
    server.close
    answering.join
  end
end
