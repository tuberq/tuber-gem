# frozen_string_literal: true

require 'securerandom'

class Tuber
  # A connection's session (tuber's `session <id>`, after 0.30.0). Tuber keeps
  # the jobs a connection in one has reserved when it drops, until their ttr
  # runs out, for the next connection to send the same ID.
  #
  # This has the ID, the socket it was last sent on, and the jobs the client
  # knows it holds. Tuber::Connection sends the commands, but for #quit.
  #
  # The ID is a secret: whoever has it can take the jobs. So it's in no error
  # or #inspect.
  #
  # @api private
  class Session
    # What tuber takes as an ID: 1 to 36 of the characters a tube name can have.
    NAME = %r{\A[A-Za-z0-9\-+/;.$_()]{1,36}\z}

    attr_reader :id

    # Set from when a command starts to go out until its reply comes (see #quit).
    attr_accessor :waiting

    # For a connection's finalizer, which also runs when the process exits: so
    # a client that's dropped without a #close gives its jobs back at once, as
    # it does without a session, and not once their ttr runs out. It mustn't
    # hold the connection, only its session.
    def self.finalizer(session)
      proc { session.quit }
    end

    # @param [String, Symbol, nil] name A fixed ID, nil for a random one
    # @raise [ArgumentError] It isn't one tuber would take
    def initialize(name = nil)
      @name = name && name.to_s
      unless @name.nil? || @name.match?(NAME)
        raise ArgumentError, "invalid session: #{name.inspect}: 1 to 36 letters, digits and - + / ; . $ _ ( )"
      end
      start_over
    end

    # Makes a new session, with a new ID unless it has a fixed one, as the old
    # one has ended.
    def start_over
      @id = @name || SecureRandom.hex(16)
      @pid = Process.pid
      @socket = nil
      @joined = false
      @waiting = false
      @held = {}
      # Whether a session by this ID can only be this client's.
      @ours = @name.nil?
    end

    # Takes a random ID in place of a fixed one, which is another client's now.
    def give_up_name
      @name = nil
      start_over
    end

    # A forked child has a copy of its parent's session, whose jobs aren't the
    # child's, so it needs one of its own.
    def forked?
      @pid != Process.pid
    end

    # Whether the ID has been sent on +socket+, whatever the server made of it.
    def sent_on?(socket)
      @socket.equal?(socket)
    end

    # Whether the last server it was sent to took it.
    def joined?
      @joined
    end

    # @return [Boolean] Whether a session the server already knew may be
    #   another process's, which had the same fixed ID
    def ours?
      @ours
    end

    # Records the answer on +socket+.
    #
    # @param [Boolean] joined Whether the server has sessions
    # @param [Array<String>] jobs The ids of those it has reserved for this one
    def sent(socket, joined:, jobs: [])
      @socket = socket
      @joined = joined
      @ours = true
      @held = jobs.to_h { |id| [id, true] }
    end

    # Records jobs the client was given.
    def reserved(*ids)
      ids.each { |id| @held[id] = true } if @joined
    end

    # Records jobs the client deleted, released or buried.
    def settled(*ids)
      ids.each { |id| @held.delete(id) }
    end

    # Whether the client holds any of the jobs +ids+, as far as it knows, or
    # any at all for +:any+.
    def holds?(ids)
      ids == :any ? @held.any? : ids.any? { |id| @held.key?(id) }
    end

    # Ends the session, so that its jobs go back to their queues now. The
    # server doesn't answer. It doesn't wait for room in the socket's buffer,
    # as it's on the way out.
    #
    # Not while a command waits for its reply, most often a worker stopped in
    # a reserve. Half of it may have gone out, and behind a reserve the server
    # reads the `quit` only once it has a job to answer with, where it sees a
    # plain close at once. Any jobs held then wait out their ttr.
    #
    # Nor from a forked child, whose socket is its parent's.
    def quit
      return if !@joined || @waiting || forked? || @socket.closed?

      @socket.write_nonblock("quit\r\n", exception: false)
    rescue StandardError
      nil # it's gone, and the server sees that for itself
    end

    def inspect
      "#<#{self.class}>"
    end
    alias to_s inspect
  end
end
