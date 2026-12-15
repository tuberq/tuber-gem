# frozen_string_literal: true

# test/outage_proxy.rb

require 'openssl'
require 'socket'

# Stands between a client and the real server, so a test can take the server
# away and bring it back on the same port: #stop closes the listener and every
# connection through it, so connects are refused, as when the server is down;
# #start listens again. #drop_next accepts connections only to close them, as
# a Docker port forward does while its container restarts.
class OutageProxy
  # How many connections reached the server, and how many were dropped.
  attr_reader :port, :accepted, :dropped

  def initialize(upstream_host, upstream_port)
    @upstream = [upstream_host, upstream_port]
    @port = nil
    @accepted = 0
    @dropped = 0
    @to_drop = 0
    start
  end

  # Closes the next +count+ connections as soon as they're accepted.
  def drop_next(count)
    @to_drop = count
  end

  def start
    @listener = listen
    @sockets = []
    @copying = []
    @acceptor = Thread.new do
      loop do
        client = @listener.accept
        if @to_drop > 0
          @to_drop -= 1
          @dropped += 1
          client.close
          next
        end
        @sockets.push(client)
        next client.close unless (stream = open_stream(client))

        upstream = TCPSocket.new(*@upstream)
        @accepted += 1
        @sockets.push(upstream)
        join(stream, upstream)
      end
    rescue IOError, SystemCallError
      nil # the listener was closed
    end
  end

  def stop
    @listener.close
    @acceptor.join
    @sockets.each { |socket| socket.shutdown rescue nil }
    @copying.each(&:join)
    @sockets.each { |socket| socket.close rescue nil }
  end

  private

  # Copies between the two until either ends, then ends both. They're shut
  # down, not closed: a close doesn't reach the other end on Linux while a
  # thread is reading from the socket, as the one copying the other way is. And
  # that thread reads from the descriptor by its number, so once the next
  # connection had the number, it would take that one's bytes. #stop closes
  # them, with no thread left reading.
  def join(*ends)
    [ends, ends.reverse].each do |from, to|
      @copying << Thread.new do
        IO.copy_stream(from, to)
      rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
        nil
      ensure
        ends.each { |io| io.to_io.shutdown rescue nil }
      end
    end
  end

  # What carries the protocol over the connection +client+, or nil to close it.
  def open_stream(client)
    client
  end

  def listen
    listener = TCPServer.new('127.0.0.1', @port || 0)
    @port = listener.addr[1]
    listener
  end
end

# An OutageProxy on a Unix socket, so the tests of `unix:` addresses run
# whatever the server under test listens on. #stop removes the socket's file,
# as tuber does when it's shut down; #crash leaves it, as a killed one does.
class UnixOutageProxy < OutageProxy
  attr_reader :path

  def initialize(path, upstream_host, upstream_port)
    @path = path
    super(upstream_host, upstream_port)
  end

  def stop
    crash
    File.delete(@path)
  end

  def crash
    OutageProxy.instance_method(:stop).bind(self).call
  end

  private

  def listen
    File.delete(@path) if File.exist?(@path)
    UNIXServer.new(@path)
  end
end

# An OutageProxy that clients connect to over HTTP, as they do to tuber's
# --http-port, and with +tls+ over HTTPS, as they do to a proxy in front of it.
# So the tests of those run whatever the server under test is.
class HttpOutageProxy < OutageProxy
  SWITCH = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tuber\r\n\r\n"

  # A certificate for localhost and 127.0.0.1, signed by itself, and its key.
  def self.make_certificate
    key = OpenSSL::PKey::EC.generate('prime256v1')
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=tuber gem tests')
    cert.public_key = key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(extensions.create_extension('basicConstraints', 'CA:TRUE', true))
    cert.add_extension(extensions.create_extension('subjectAltName', 'DNS:localhost,IP:127.0.0.1'))
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    [cert, key]
  end

  # The one a proxy uses unless it's given another. This process trusts it, as
  # it would one named in SSL_CERT_FILE, which OpenSSL reads when it's loaded.
  CERTIFICATE = make_certificate
  OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE.add_cert(CERTIFICATE.first)

  # The requests that have arrived, each a String, and what the client offered
  # to speak over TLS.
  attr_reader :requests, :offered

  def initialize(upstream_host, upstream_port, tls: false, certificate: CERTIFICATE)
    @tls = tls
    @certificate = certificate
    @requests = []
    @answers = []
    super(upstream_host, upstream_port)
  end

  # Answers the next requests with +answers+, one each, rather than switching.
  # Only an answer that's a switch gets a connection to the server.
  def answer_next(*answers)
    @answers.concat(answers)
  end

  private

  def open_stream(client)
    stream = @tls ? start_tls(client) : client
    request = +''
    request << stream.readline until request.end_with?("\r\n\r\n")
    @requests << request
    answer = @answers.shift || SWITCH
    stream.write(answer)
    return stream if answer.start_with?('HTTP/1.1 101')

    stream.close
    nil
  rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
    nil # the client gave up first
  end

  def start_tls(client)
    context = OpenSSL::SSL::SSLContext.new
    context.cert, context.key = @certificate
    # Picks HTTP/2 if it can, as Caddy does.
    context.alpn_select_cb = ->(offered) { (@offered = offered).include?('h2') ? 'h2' : offered.first }
    stream = OpenSSL::SSL::SSLSocket.new(client, context)
    stream.sync_close = true
    stream.accept
  end
end
