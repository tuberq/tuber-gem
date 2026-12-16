# frozen_string_literal: true

# test/put_batch_test.rb

require File.expand_path('../test_helper', __FILE__)

# Limits for the tests that script the server's replies.
PUT_BATCH_LIMITS = {
  max_put_batch: 1000, max_put_batch_bytes: 16 << 20, max_reserve_batch: 1000,
  max_delete_batch: 1000, max_job_size: 1 << 20, put_tube: false,
}.freeze

# What every server does: put-batch where the server has it, one put per job
# elsewhere. These pass the same on beanstalkd, tuber 0.17 and a tuber with
# put-batch.
describe "Tuber::Tube#put_batch" do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @tube = @beanstalk.tubes["gemtest.batch.#{rand(1 << 30)}"]
  end

  after do
    Tuber.configure.job_serializer = lambda { |b| b }
    Tuber.configure.job_parser = lambda { |b| b }
  end

  it "puts every job into its tube, in order, with its options" do
    results = @tube.put_batch([["one", { pri: 10 }], ["two", { delay: 5, ttr: 30 }], ["three"]])

    assert_equal %w[INSERTED INSERTED INSERTED], results.map { |r| r[:status] }
    jobs = results.map { |r| @beanstalk.jobs.find(r[:id]) }
    assert_equal %w[one two three], jobs.map(&:body)
    assert_equal [10, 65536, 65536], jobs.map(&:pri)
    assert_equal [120, 30, 120], jobs.map(&:ttr)
    assert_equal [0, 5, 0], jobs.map(&:delay)
    assert_equal [@tube.name], jobs.map(&:tube).uniq
    assert_operator results[0][:id].to_i, :<, results[2][:id].to_i
  end

  it "puts into its own tube, whatever the connection used last" do
    @beanstalk.tubes.use("gemtest.batch.other")
    @tube.put_batch([["mine"]])
    assert_equal "mine", @tube.peek(:ready).body
  end

  it "serialises each body with job_serializer" do
    Tuber.configure.job_serializer = lambda { |b| JSON.dump(b) }
    results = @tube.put_batch([[{ "n" => 1 }], [{ "n" => 2 }, { pri: 5 }]])
    assert_equal ['{"n":1}', '{"n":2}'], results.map { |r| @beanstalk.jobs.find(r[:id]).body }
  end

  it "counts a multibyte body in bytes" do
    results = @tube.put_batch([["café ünïcode"], ["plain"]])
    assert_equal "café ünïcode", @beanstalk.jobs.find(results[0][:id]).body.force_encoding("UTF-8")
  end

  it "returns [] for no jobs, sending nothing" do
    assert_sends_nothing { assert_equal [], @tube.put_batch([]) }
  end

  it "refuses anything but [body, options] pairs, sending nothing" do
    @beanstalk.connection.batch_limits # read now, so the refusals are what send nothing
    assert_sends_nothing do
      [
        ["one", "two"],                 # bodies, not pairs
        [{ body: "x", pri: 1 }],        # a Hash can't be told from a Hash body
        [["x", { pri: 1 }, "extra"]],
        [["x", "pri"]],
        [[]],
      ].each do |jobs|
        err = assert_raises(ArgumentError, jobs.inspect) { @tube.put_batch(jobs) }
        assert_match(/\[body, options\] pairs/, err.message)
      end
    end
  end

  it "refuses a job with an option put would refuse, sending nothing" do
    err = assert_sends_nothing do
      assert_raises(ArgumentError) { @tube.put_batch([["fine"], ["xyz", { idp: "x\r\ndelete 1" }]]) }
    end
    assert_match(/invalid idp: key/, err.message)
  end

  it "refuses a body over max-job-size before sending any job" do
    max = @beanstalk.connection.batch_limits[:max_job_size]
    @beanstalk.tubes.use(@tube.name)
    err = assert_sends_nothing do
      assert_raises(Tuber::JobTooBigError) { @tube.put_batch([["fits"], ["x" * (max + 1)]]) }
    end
    assert_equal [], err.inserted
    assert_equal "JOB_TOO_BIG", err.status
    assert_match(/job 1 of the batch is #{max + 1} bytes/, err.message)
  end

  it "sends one put per job when the server has no put-batch" do
    override_batch_limits(@beanstalk, max_put_batch: nil, max_put_batch_bytes: nil, put_tube: false)
    sent = record_commands

    results = @tube.put_batch([["one", { pri: 7 }], ["two"]])

    assert_equal 2, results.size
    assert_equal ["put 7 0 120 3\r\none", "put 65536 0 120 3\r\ntwo"], sent.grep(/\Aput/)
    assert_equal %w[one two], results.map { |r| @beanstalk.jobs.find(r[:id]).body }
  end

  it "raises a put's refusal partway through, with the results of the jobs before it" do
    override_batch_limits(@beanstalk, max_put_batch: nil)
    @beanstalk.tubes.use(@tube.name) # now, so the only commands sent below are the puts
    refusal = Tuber::OutOfStorageError.new("OUT_OF_STORAGE", "put")
    @beanstalk.connection.stubs(:transmit).returns({ status: "INSERTED", id: "1" }).then.raises(refusal)

    err = assert_raises(Tuber::OutOfStorageError) { @tube.put_batch([["one"], ["two"], ["three"]]) }
    assert_equal [{ status: "INSERTED", id: "1" }], err.inserted
    assert_equal 0, err.in_doubt # refused: it didn't get in
  ensure
    @beanstalk.connection.unstub(:transmit) # for the teardown
  end

  describe "on a Tuber" do
    before { require_tuber! }

    it "returns an idp: duplicate's id and state" do
      results = @tube.put_batch([["first", { idp: "same" }], ["again", { idp: "same" }]])
      assert_equal results[0][:id], results[1][:id]
      assert_nil results[0][:state]
      assert_equal "READY", results[1][:state]
    end

    it "waits out DRAINING, then raises it with the jobs that got in" do
      @tube.put("first", idp: "drain-dup")
      admin = Tuber.new(tuber_address)
      admin.drain
      @beanstalk.connection.stubs(:sleep)

      # A duplicate is answered before a draining server refuses a new job.
      err = assert_raises(Tuber::DrainingError) do
        @tube.put_batch([["first", { idp: "drain-dup" }], ["new"]])
      end
      assert_equal 1, err.inserted.size
      assert_equal "READY", err.inserted[0][:state]
    ensure
      if admin
        admin.undrain
        admin.tubes[@tube.name].clear # the drain closed @beanstalk's connection
        admin.close
      end
    end
  end
end

# The put-batch exchange, against replies scripted on the socket: the jobs and
# the replies are whatever each test says, so any server will do underneath.
describe "Tuber::Tube#put_batch sending put-batch" do
  before do
    @client = Tuber.new(tuber_address)
    @conn = @client.connection
    @tube = @client.tubes["default"] # already the used tube: no `use` to answer
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS)
    @socket = @conn.connection
    @writes = writes = []
    @socket.stubs(:write).with { |data| writes << data.to_s.b; true }
  end

  after do
    @client.close
  end

  def replies(*lines)
    @socket.stubs(:readline).returns(*lines.map { |l| "#{l}\r\n" })
  end

  def job_line(body, args = nil)
    args ||= "65536 0 120 #{body.bytesize}"
    "#{args}\r\n#{body}\r\n"
  end

  def put_batch_write(*job_lines)
    frame = job_lines.join
    "put-batch #{job_lines.size} #{frame.bytesize}\r\n#{frame}".b
  end

  it "writes the header and frame at once, and returns each job's result" do
    replies "INSERTED_BATCH 3", "INSERTED 41", "INSERTED 7 READY", "INSERTED 42"
    results = @tube.put_batch([["one", { pri: 10 }], ["two", { idp: "report-42" }], ["three"]])

    assert_equal [
      { status: "INSERTED", id: "41" },
      { status: "INSERTED", id: "7", state: "READY" },
      { status: "INSERTED", id: "42" },
    ], results
    assert_equal [put_batch_write(job_line("one", "10 0 120 3"), job_line("two", "65536 0 120 3 idp:report-42"),
                                  job_line("three"))], @writes
  end

  it "raises a refusal partway, with the results of the jobs before it" do
    replies "INSERTED_BATCH 2", "INSERTED 41", "OUT_OF_STORAGE"
    err = assert_raises(Tuber::OutOfStorageError) { @tube.put_batch([["a"], ["b"], ["c"], ["d"]]) }
    assert_equal [{ status: "INSERTED", id: "41" }], err.inserted
    assert_equal 0, err.in_doubt
    assert_equal 1, @writes.size
  end

  it "reads the last line's status, not the count, for a refusal of the last job" do
    replies "INSERTED_BATCH 2", "INSERTED 41", "OUT_OF_MEMORY"
    err = assert_raises(Tuber::OutOfMemoryError) { @tube.put_batch([["a"], ["b"]]) }
    assert_equal [{ status: "INSERTED", id: "41" }], err.inserted
  end

  it "raises a job's BAD_FORMAT CYCLE as BadFormatError" do
    replies "INSERTED_BATCH 1", "BAD_FORMAT CYCLE"
    err = assert_raises(Tuber::BadFormatError) { @tube.put_batch([["a", { grp: "x", aft: "y" }]]) }
    assert_equal [], err.inserted
  end

  it "raises a refusal of a whole chunk with only the chunks before it" do
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch: 2))
    replies "INSERTED_BATCH 2", "INSERTED 1", "INSERTED 2", "INTERNAL_ERROR"
    err = assert_raises(Tuber::InternalError) { @tube.put_batch([["a"], ["b"], ["c"]]) }
    assert_equal %w[1 2], err.inserted.map { |r| r[:id] }
    assert_equal 2, @writes.size
  end

  it "doesn't resend after the connection drops, and heals it" do
    @socket.stubs(:readline).raises(EOFError)
    assert_raises(EOFError) { @tube.put_batch([["a"], ["b"]]) }
    assert_equal 1, @writes.size
    refute_same @socket, @conn.connection
  end

  it "waits out DRAINING and resends from the refused job" do
    @conn.expects(:sleep).with(Tuber::Connection::DEFAULT_RETRY_INTERVAL).once
    replies "INSERTED_BATCH 2", "INSERTED 7 READY", "DRAINING", "INSERTED_BATCH 1", "INSERTED 8"

    results = @tube.put_batch([["dup", { idp: "k" }], ["new"]])

    assert_equal [{ status: "INSERTED", id: "7", state: "READY" }, { status: "INSERTED", id: "8" }], results
    assert_equal put_batch_write(job_line("new")), @writes.last
  end

  it "waits out a DRAINING chunk refused whole" do
    @conn.stubs(:sleep)
    replies "DRAINING", "INSERTED_BATCH 1", "INSERTED 8"
    assert_equal [{ status: "INSERTED", id: "8" }], @tube.put_batch([["new"]])
    assert_equal 2, @writes.size
  end

  it "raises DrainingError when the server stays draining" do
    @conn.expects(:sleep).twice
    replies "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING"
    err = assert_raises(Tuber::DrainingError) { @tube.put_batch([["a"]]) }
    assert_equal [], err.inserted
    assert_equal 3, @writes.size
    assert_nil @conn.connection # dropped, as after a put that stays draining
  end

  it "drops the socket under the lock when it gives up on a draining server" do
    held = record_drops(@conn)
    @conn.stubs(:sleep)
    replies "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING"
    assert_raises(Tuber::DrainingError) { @tube.put_batch([["a"]]) }
    assert_equal [true], held
  end

  it "reconnects on the next command after giving up on a draining server" do
    # Giving up used to close the connection as #close does, so every later
    # command raised NotConnected until reconnect!.
    @conn.stubs(:sleep)
    replies "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING", "INSERTED_BATCH 1", "DRAINING"
    assert_raises(Tuber::DrainingError) { @tube.put_batch([["a"]]) }

    assert_equal "default", @client.tubes.used.name
    refute_same @socket, @conn.connection
  end

  it "names the tube on every job where the server takes that, and counts it toward max-put-batch-bytes" do
    named = job_line("abc", "65536 0 120 3 tube:emails")
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch_bytes: 2 * named.bytesize, put_tube: true))
    replies "INSERTED_BATCH 2", "INSERTED 1", "INSERTED 2", "INSERTED_BATCH 1", "INSERTED 3"
    @client.tubes["emails"].put_batch([["abc"], ["abc"], ["abc"]])

    assert_equal [put_batch_write(named, named), put_batch_write(named)], @writes # and no `use`
  end

  it "splits a call by max-put-batch" do
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch: 2))
    replies "INSERTED_BATCH 2", "INSERTED 1", "INSERTED 2",
            "INSERTED_BATCH 2", "INSERTED 3", "INSERTED 4",
            "INSERTED_BATCH 1", "INSERTED 5"
    results = @tube.put_batch(%w[a b c d e].map { |b| [b] })

    assert_equal %w[1 2 3 4 5], results.map { |r| r[:id] }
    assert_equal ["put-batch 2 ", "put-batch 2 ", "put-batch 1 "], @writes.map { |w| w[/\Aput-batch \d+ /] }
  end

  it "splits a call by max-put-batch-bytes, sending a job over it alone" do
    bytes = job_line("abc").bytesize
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch_bytes: 2 * bytes))
    replies "INSERTED_BATCH 2", "INSERTED 1", "INSERTED 2",
            "INSERTED_BATCH 1", "INSERTED 3",
            "INSERTED_BATCH 1", "INSERTED 4"
    @tube.put_batch([["abc"], ["abc"], ["x" * (2 * bytes)], ["abc"]])

    assert_equal [put_batch_write(job_line("abc"), job_line("abc")), put_batch_write(job_line("x" * (2 * bytes))),
                  put_batch_write(job_line("abc"))], @writes
  end

  it "drops the socket on a count it can't read past, and reconnects on the next command" do
    replies "INSERTED_BATCH 5"
    err = assert_raises(Tuber::UnexpectedResponse) { @tube.put_batch([["a"], ["b"]]) }
    assert_equal [[], 2], [err.inserted, err.in_doubt] # the reply didn't say
    assert_nil @conn.connection

    # It used to close the connection as #close does, for good.
    assert_equal "default", @client.tubes.used.name
    refute_same @socket, @conn.connection
  end

  describe "when the connection fails" do
    # A bare socket error, with nothing to say that the chunks before the
    # one in flight got in: resending everything duplicated them, and
    # resending nothing lost the jobs never sent.
    it "says which jobs got in, which are in doubt, and so which never went" do
      @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch: 2))
      @socket.stubs(:readline).returns("INSERTED_BATCH 2\r\n", "INSERTED 1\r\n", "INSERTED 2\r\n").then.raises(EOFError)

      err = begin
        @tube.put_batch([["a"], ["b"], ["c"], ["d"], ["e"]])
        nil
      rescue Tuber::PutBatchFailure => e
        e
      end

      assert_kind_of EOFError, err # its class kept: a rescue of it still works
      assert_equal %w[1 2], err.inserted.map { |r| r[:id] }
      assert_equal 2, err.in_doubt # c and d went in the chunk whose reply was lost; e never went
      assert_equal 2, @writes.size
    end

    it "says the same when the reconnect after the drop fails too" do
      @conn.stubs(:sleep)
      @socket.stubs(:readline).raises(EOFError)
      TCPSocket.stubs(:new).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { @tube.put_batch([["a"], ["b"]]) }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[], 2], [err.inserted, err.in_doubt]
    end

    it "has nothing in doubt when the reconnect before a chunk fails" do
      @conn.send(:_drop_socket) # lost: the next command reconnects first
      TCPSocket.stubs(:new).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { @tube.put_batch([["a"], ["b"]]) }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[], 0], [err.inserted, err.in_doubt]
      assert_empty @writes
    end

    it "has nothing in doubt when the `use` before any job fails" do
      other = @client.tubes["gemtest.batch.other"]
      @conn.send(:_drop_socket)
      TCPSocket.stubs(:new).raises(Errno::ECONNREFUSED.new)

      err = assert_raises(Tuber::NotConnected) { other.put_batch([["a"]]) }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[], 0], [err.inserted, err.in_doubt]
    end

    it "has the one put in doubt where the server has no put-batch" do
      @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_put_batch: nil))
      @socket.stubs(:readline).returns("INSERTED 1\r\n").then.raises(Errno::ECONNRESET)

      err = assert_raises(Errno::ECONNRESET) { @tube.put_batch([["a"], ["b"], ["c"]]) }
      assert_kind_of Tuber::PutBatchFailure, err
      assert_equal [[{ status: "INSERTED", id: "1" }], 1], [err.inserted, err.in_doubt]
      assert_equal 2, @writes.size
    end
  end
end

describe "Tuber::Connection#batch_limits" do
  before do
    @client = Tuber.new(tuber_address)
    @conn = @client.connection
  end

  after do
    @client.close
  end

  it "reads the server's limits from stats" do
    limits = @conn.batch_limits
    assert limits.frozen?
    assert_equal Tuber::Connection::BATCH_LIMIT_FIELDS.keys + [:put_tube], limits.keys
    assert_kind_of Integer, limits[:max_job_size]
    if limits[:max_put_batch]
      assert_kind_of Integer, limits[:max_put_batch_bytes]
      assert_kind_of Integer, limits[:max_reserve_batch]
      assert_kind_of Integer, limits[:max_delete_batch]
    end
  end

  it "reads them once per socket, and again after a reconnect" do
    @conn.expects(:_read_batch_limits).twice.returns(PUT_BATCH_LIMITS)
    @conn.batch_limits
    @conn.batch_limits
    @conn.reconnect!
    assert_equal PUT_BATCH_LIMITS, @conn.batch_limits
  end

  it "won't send a chunk on a socket its limits weren't read on" do
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS)
    limits = @conn.batch_limits
    @conn.reconnect!
    @conn.connection.expects(:write).never
    assert_nil @conn.send(:_put_batch_chunk, [["65536 0 120 1", "x"]], limits)
  end

  it "says whether a put can name its tube by the server's version" do
    {
      "tuber 0.32.0" => true, "tuber 0.32.1-dev" => true, "tuber 0.100.0" => true, "tuber 1.0.0" => true,
      "tuber 0.31.9" => false, "tuber 0.3.11" => false,
      "1.13" => false, 1.13 => false, 33.0 => false, "1.13+7.gabc" => false, "other 0.32.0" => false, nil => false,
    }.each do |version, takes_it|
      @conn.reconnect!
      @conn.stubs(:parse_response).returns(body: { 'version' => version })
      assert_equal takes_it, @conn.batch_limits[:put_tube], version.inspect
    ensure
      @conn.unstub(:parse_response)
    end
  end
end

describe "batch command limits, against scripted replies" do
  before do
    @client = Tuber.new(tuber_address, session: false)
    @conn = @client.connection
    @writes = writes = []
    @conn.connection.stubs(:write).with { |data| writes << data.to_s; true }
    @conn.connection.stubs(:readline).returns("RESERVED_BATCH 0\r\n")
    without_reserve_meta(@client) # these are about the reserve-batch alone
  end

  after do
    @client.close
  end

  it "caps reserve_batch's count at max-reserve-batch" do
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_reserve_batch: 2))
    assert_equal [], @conn.reserve_batch(10)
    assert_equal ["reserve-batch 2\r\n"], @writes
  end

  it "caps reserve_batch at 1000 when the server doesn't report max-reserve-batch" do
    @conn.stubs(:_read_batch_limits).returns(PUT_BATCH_LIMITS.merge(max_reserve_batch: nil))
    @conn.reserve_batch(5000, 1)
    assert_equal ["reserve-batch 1000 1\r\n"], @writes
  end

  it "returns zeros for delete_batch([]), sending nothing" do
    assert_equal({ deleted: 0, not_found: 0 }, @conn.delete_batch([]))
    assert_equal [], @writes
  end
end

describe "batch command limits" do
  before do
    require_tuber!
    @beanstalk = Tuber.new(tuber_address)
    @conn = @beanstalk.connection
  end

  it "reserves up to count when count is over the server's limit" do
    tube = @beanstalk.tubes["gemtest.cap.#{rand(1 << 30)}"]
    tube.put_batch([["a"], ["b"]])
    @beanstalk.tubes.watch!(tube.name)
    jobs = @beanstalk.tubes.reserve_batch(5000)
    assert_equal %w[a b], jobs.map(&:body)
    jobs.each(&:delete)
  end

  it "splits delete_batch by max-delete-batch and adds up the counts" do
    override_batch_limits(@beanstalk, max_delete_batch: 2)
    chunks = []
    @conn.singleton_class.prepend(Module.new do
      define_method(:_delete_batch) { |ids| chunks << ids.size; super(ids) }
    end)
    tube = @beanstalk.tubes["gemtest.del.#{rand(1 << 30)}"]
    ids = tube.put_batch(%w[a b c d e].map { |b| [b] }).map { |r| r[:id] }

    assert_equal({ deleted: 5, not_found: 1 }, @conn.delete_batch(ids + [999_999_999]))
    assert_equal [2, 2, 2], chunks
    assert_nil tube.peek(:ready)
  end
end

# Against a tuber with put-batch: these skip elsewhere, and in CI until
# ghcr.io/tuberq/tuber:latest has it.
describe "Tuber::Tube#put_batch on a server with put-batch" do
  before do
    require_put_batch!
    @beanstalk = Tuber.new(tuber_address)
    @tube = @beanstalk.tubes["gemtest.putbatch.#{rand(1 << 30)}"]
    @sent = sent = []
    @beanstalk.connection.connection.singleton_class.prepend(Module.new do
      define_method(:write) { |data| sent << data.to_s[/\A[^\r\n]*/]; super(data) }
    end)
  end

  it "sends one put-batch, and the jobs land in order" do
    results = @tube.put_batch([["one"], ["two", { idp: "lb" }], ["three"], ["two again", { idp: "lb" }]])

    assert_equal 1, @sent.grep(/\Aput-batch 4 /).size
    assert_empty @sent.grep(/\Aput /)
    assert_equal [nil, nil, nil, "READY"], results.map { |r| r[:state] }
    assert_equal results[1][:id], results[3][:id]
    @beanstalk.tubes.watch!(@tube.name)
    assert_equal %w[one two three], @beanstalk.tubes.reserve_batch(10).map { |j| j.delete; j.body }
  end

  it "splits a call over max-put-batch, and every job gets in" do
    count = @beanstalk.connection.batch_limits[:max_put_batch] * 2 + 1
    results = @tube.put_batch(Array.new(count) { |i| ["job #{i}"] })

    assert_equal count, results.map { |r| r[:id] }.uniq.size
    assert_equal 3, @sent.grep(/\Aput-batch /).size
    assert_equal count, @tube.stats.current_jobs_ready
  ensure
    @tube.flush
  end

  it "raises a refusal partway, with the jobs before it in" do
    # A two-group cycle, which only the server can see. It refuses the job
    # that closes it (tuber checks delayed jobs for one).
    a, b = "gemtest.a#{rand(1 << 30)}", "gemtest.b#{rand(1 << 30)}"
    err = assert_raises(Tuber::BadFormatError) do
      @tube.put_batch([["fine"], ["in a", { grp: a, aft: b, delay: 5 }], ["in b", { grp: b, aft: a, delay: 5 }],
                       ["untried"]])
    end
    assert_equal 2, err.inserted.size
    assert_equal ["fine", "in a"], err.inserted.map { |r| @beanstalk.jobs.find(r[:id]).body }
    assert_equal 1, @sent.grep(/\Aput-batch 4 /).size
  end
end
