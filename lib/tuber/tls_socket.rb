# frozen_string_literal: true

require 'openssl'

class Tuber
  # A connection to a proxy that adds TLS, for an +https://+ address (see
  # Tuber::HttpAddress). It fails as a TCP socket does, so what uses it needn't
  # know which it has. Loaded only once there's such an address.
  #
  # @api private
  class TlsSocket < OpenSSL::SSL::SSLSocket
    # Starts TLS on +tcp+, checking that the certificate is +host+'s and comes
    # from an authority the system trusts, or one in SSL_CERT_FILE.
    #
    # @param [TCPSocket] tcp
    # @param [String] host A name or an IP address
    # @return [Tuber::TlsSocket] Closing it closes +tcp+
    # @raise [OpenSSL::SSL::SSLError] The certificate is no good
    # @raise [IOError, SystemCallError] TLS didn't start
    def self.start(tcp, host)
      named = !host.match?(/:|\A[\d.]+\z/) # not an IP address
      context = OpenSSL::SSL::SSLContext.new
      context.set_params(verify_hostname: named) # an address is checked below
      # Only HTTP/1.1 has an upgrade, and a proxy offered both would pick 2.
      context.alpn_protocols = ['http/1.1']

      socket = new(tcp, context)
      socket.sync_close = true
      # Names the site to the proxy, which TLS has for names alone.
      socket.hostname = host if named
      begin
        socket.connect
      rescue OpenSSL::SSL::SSLError => ex
        raise unless socket.verify_result == OpenSSL::X509::V_OK

        # Anything but the certificate can pass, as a proxy that's starting
        # does, so it's a failed connect to try again.
        raise IOError, "#{ex.message} (tuber has no TLS of its own: https:// is for a proxy in front that does)"
      end
      socket.post_connection_check(host)
      socket
    end

    # The SSLErrors an open connection gets all mean that it's lost, most
    # often that the other end went without TLS's goodbye, as a killed proxy
    # does. A TCP socket says so with an EOFError.
    %i[readline read write].each do |name|
      define_method(name) do |*args|
        super(*args)
      rescue OpenSSL::SSL::SSLError => ex
        raise EOFError, ex.message
      end
    end

    # The openssl gem has had this, and kept to it, since 3.3 (Ruby 3.4).
    # Before, it can be set but reads and writes over TLS don't heed it.
    def timeout=(seconds)
      to_io.timeout = seconds
    end
  end
end
