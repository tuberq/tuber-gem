# frozen_string_literal: true

class Tuber
  # An +http://+ or +https://+ address: tuber's `--http-port` (Tuber 0.30.0),
  # or a proxy in front of it, which can add TLS. The connection starts as an
  # HTTP request to upgrade, and once the server answers `101 Switching
  # Protocols` it carries the ordinary protocol.
  #
  # @api private
  class HttpAddress
    FORM = %r{
      \A(?<scheme>https?)://
      (?<host>\[[\h:.]+\]|[\w.-]+)
      (?::(?<port>\d+))?
      (?<path>/[!-"$-~]*)?\z   # printable ASCII but for a #
    }x.freeze

    DEFAULT_PORTS = { 'http' => 80, 'https' => 443 }.freeze

    # Where a server takes the upgrade, unless the address has a path.
    DEFAULT_PATH = '/tuber'

    # @return [String] The host to connect to, an IPv6 one without its brackets
    attr_reader :host
    # @return [Integer] The port, the scheme's own unless given
    attr_reader :port
    # @return [String] Where to ask for the upgrade
    attr_reader :path

    # Whether +address+ is one of these, good or not.
    def self.match?(address)
      address.start_with?('http://', 'https://')
    end

    # @param [String] address http[s]://host[:port][/path]
    # @raise [ArgumentError] It isn't that
    def initialize(address)
      # An @ before the path is a user or password's. One in the path is the
      # path's: RFC 3986 allows it, and a proxy may route on it.
      if address[%r{\A[^/]*//([^/?#]*)}, 1]&.include?('@')
        raise ArgumentError, "a user or password in the address isn't sent, so leave it out"
      end

      parts = FORM.match(address)
      @port = parts[:port] ? parts[:port].to_i : DEFAULT_PORTS[parts[:scheme]] if parts
      raise ArgumentError, "expected http[s]://host[:port][/path]" unless parts && @port.between?(1, 65535)

      @scheme = parts[:scheme]
      @bracketed_host = parts[:host]
      @host = @bracketed_host.delete('[]')
      @path = [nil, '/'].include?(parts[:path]) ? DEFAULT_PATH : parts[:path]
    end

    def tls?
      @scheme == 'https'
    end

    # The address in full, so that a message leaves no doubt which port and
    # path were tried.
    def to_s
      "#{@scheme}://#{@bracketed_host}:#{port}#{path}"
    end

    # Asks the server at the other end of +socket+ to switch to tuber's
    # protocol. What arrives behind its answer is the protocol's, and is left
    # in the socket's buffer for it.
    #
    # @param [IO, Tuber::TlsSocket] socket
    # @raise [Tuber::NotUpgraded] It answered anything else
    def upgrade(socket)
      socket.write("GET #{path} HTTP/1.1\r\n" \
                   "Host: #{host_header}\r\n" \
                   "Connection: Upgrade\r\n" \
                   "Upgrade: tuber\r\n" \
                   "User-Agent: tuber-ruby/#{VERSION}\r\n" \
                   "\r\n")

      # Binary, as what isn't valid text would make the matching below raise.
      answer = socket.readline.b.chomp
      status = answer[%r{\AHTTP/1\.\d (\d{3})(?: |\z)}, 1]
      # tuber's queue port answers each line of the request as a command.
      unless status
        raise NotUpgraded.new(nil, "it didn't answer in HTTP, but #{answer.inspect}: " \
                                   "if that's tuber's queue port, give it as #{@bracketed_host}:#{port}")
      end

      headers = read_headers(socket)
      protocols = headers['upgrade'].to_s.split(',').map { |name| name.strip.downcase }
      return if status == '101' && protocols.include?('tuber')

      raise NotUpgraded.new(status.to_i, "it answered #{answer.split(' ', 2).last.inspect}#{hint(status, headers)}")
    end

    private

    # Without the scheme's own port, as browsers and curl have it, since a
    # proxy may compare it with a bare host.
    def host_header
      port == DEFAULT_PORTS[@scheme] ? @bracketed_host : "#{@bracketed_host}:#{port}"
    end

    # @return [Hash{String => String}] by name in lower case
    def read_headers(socket)
      headers = {}
      until (line = socket.readline.b.chomp).empty?
        name, value = line.split(':', 2)
        headers[name.to_s.downcase] = value.to_s.strip
      end
      headers
    end

    # What a refusal likely means.
    def hint(status, headers)
      case status
      when '101'  then ", but to #{headers['upgrade'].inspect}, not tuber"
      when /\A2/  then ": something other than tuber is there"
      when /\A3/  then headers['location'] ? ", to #{headers['location'].inspect}" : ""
      when '400'  then tls? ? "" : ": if that's a port with TLS, give it as https://"
      when '401'  then ": it wants a credential, which this gem can't send yet"
      when '404'  then ": no tuber there. A path replaces /tuber, so behind a proxy's /queues it's /queues/tuber"
      when '426'  then ": the upgrade didn't reach tuber, so a proxy in front may not pass it on"
      when '502'  then ": the proxy in front can't reach tuber"
      when '503'  then ": tuber may be starting or stopping"
      else ""
      end
    end
  end
end
