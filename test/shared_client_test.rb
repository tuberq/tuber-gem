# frozen_string_literal: true

require File.expand_path('../test_helper', __FILE__)

# Several threads putting through one client. From Tuber 0.32.0 each put names
# its tube. Elsewhere the tube it goes to is the connection's, set by the `use`
# before it, so nothing else may come between the two.
describe "a client shared by threads" do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @ours = @beanstalk.tubes['gemtest.shared.ours']
    @theirs = @beanstalk.tubes['gemtest.shared.theirs']
    @started = []
  end

  after do
    @started.each(&:join)
  end

  # Runs the block once, in the thread that sent it, as soon as +command+ is
  # answered and before anything is done with the answer.
  def once_answered(command, &block)
    waiting = true
    @beanstalk.connection.singleton_class.prepend(Module.new do
      define_method(:transmit) do |sent, **options|
        # Empty **options must not be forwarded: on Ruby 2.7 it arrives as an
        # extra positional {} at the receiver.
        response = options.empty? ? super(sent) : super(sent, **options)
        if waiting && sent == command
          waiting = false
          block.call
        end
        response
      end
    end)
  end

  # Has another thread run the block at that moment. It's given time to finish,
  # which it has no use for if it's made to wait its turn.
  def another_thread_once_answered(command, &block)
    once_answered(command) do
      @started << Thread.new(&block)
      @started.last.join(0.2)
    end
  end

  def tube_of(id)
    @beanstalk.jobs.find(id).tube
  end

  # The tube the server has the connection on, and the one the gem thinks it's on.
  def tubes_used
    [@beanstalk.tubes.used.name, @beanstalk.connection.tube_used]
  end

  describe "with another thread putting between its use and its command" do
    before do
      # As any server but a Tuber from 0.32.0, where a put needs no use.
      override_batch_limits(@beanstalk, put_tube: false)
      @beanstalk.tubes.use('default')
      @their_id = nil
    end

    def interrupt
      another_thread_once_answered("use #{@ours.name}") { @their_id = @theirs.put('theirs')[:id] }
    end

    it "should put each job on its own tube" do
      interrupt
      id = @ours.put('ours')[:id]
      @started.each(&:join)

      assert_equal @ours.name, tube_of(id)
      assert_equal @theirs.name, tube_of(@their_id)
    end

    it "should put a whole batch on its own tube" do
      interrupt
      ids = @ours.put_batch([['one'], ['two'], ['three']]).map { |result| result[:id] }
      @started.each(&:join)

      assert_equal [@ours.name] * 3, ids.map { |id| tube_of(id) }
      assert_equal @theirs.name, tube_of(@their_id)
    end

    it "should peek at its own tube" do
      @ours.put('ours')
      @beanstalk.tubes.use('default')
      interrupt

      assert_equal 'ours', @ours.peek(:ready).body
    end

    it "should kick its own tube's jobs" do
      @ours.put('ours', :delay => 100)
      @beanstalk.tubes.use('default')
      interrupt

      assert_equal '1', @ours.kick(5)[:id]
    end
  end

  describe "for the tube the gem thinks is used" do
    before do
      @beanstalk.tubes.use('default')
    end

    it "should be the server's after two threads use one at once" do
      another_thread_once_answered("use #{@ours.name}") { @beanstalk.tubes.use(@theirs.name) }
      @beanstalk.tubes.use(@ours.name)
      @started.each(&:join)

      assert_equal [@theirs.name] * 2, tubes_used
      assert_equal @ours.name, tube_of(@ours.put('ours')[:id])
    end

    it "should be the server's after a reconnect just as a use is answered" do
      once_answered("use #{@ours.name}") { @beanstalk.reconnect! }
      @beanstalk.tubes.use(@ours.name)

      assert_equal [@ours.name] * 2, tubes_used
    end

    it "should be the server's after a use sent with transmit" do
      @beanstalk.connection.transmit("use #{@ours.name}")

      assert_equal [@ours.name] * 2, tubes_used
    end

    it "should be as it was after a use the server refused" do
      @beanstalk.tubes.use(@ours.name)
      assert_raises(Tuber::InvalidTubeName) { @beanstalk.tubes.use('; ') }

      assert_equal [@ours.name] * 2, tubes_used
    end
  end

  # With a Mutex the thread that had it took it again before the other woke.
  it "should let another thread put while one puts in a loop" do
    done = false
    @started << Thread.new { @theirs.put('theirs') until done }
    sleep 0.05

    5.times { assert Thread.new { @ours.put('ours') }.join(5), "the put waited for the loop" }
  ensure
    done = true
    @started.each(&:join)
    [@ours, @theirs].each { |tube| tube.flush if tuber_server? }
  end

  it "should put every job on its thread's tube, with another thread using others" do
    done = false
    @started << Thread.new { %w[default gemtest.shared.other].cycle { |name| done ? break : @beanstalk.tubes.use(name) } }
    putters = Array.new(6) do |n|
      Thread.new do
        tube = @beanstalk.tubes["gemtest.shared.#{n}"]
        ids = Array.new(30) { tube.put('one')[:id] } + tube.put_batch([['many']] * 30).map { |result| result[:id] }
        [tube.name, ids]
      end
    end
    putters.map(&:value).each { |name, ids| assert_equal [name] * 60, ids.map { |id| tube_of(id) } }
  ensure
    done = true
  end

  describe "where a put can name its tube" do
    before do
      require_put_tube!
    end

    it "should send no use, and ask the server only once" do
      lines = record_lines
      @ours.put('ours')
      @theirs.put('theirs', :pri => 7, :idp => 'one')
      @ours.put_batch([['one']])
      @beanstalk.tubes['default'].put('default')

      assert_equal 'stats', lines[0]
      assert_equal "put 65536 0 120 4 tube:#{@ours.name}", lines[1]
      assert_equal "put 7 0 120 6 idp:one tube:#{@theirs.name}", lines[2]
      assert_match(/\Aput-batch 1 /, lines[3])
      assert_equal 'put 65536 0 120 7 tube:default', lines[4]
      assert_equal 5, lines.size
    end

    it "should leave the tube in use as it was" do
      @beanstalk.tubes.use(@theirs.name)
      ids = [@ours.put('ours')[:id], @ours.put_batch([['one']])[0][:id]]

      assert_equal [@ours.name] * 2, ids.map { |id| tube_of(id) }
      assert_equal [@theirs.name] * 2, tubes_used
    end

    it "should put on its own tube whatever is sent with transmit" do
      @ours.put('ours')
      another = Thread.new { 200.times { @beanstalk.connection.transmit("use #{@theirs.name}") } }
      ids = Array.new(200) { @ours.put('ours')[:id] }
      another.join

      assert_equal [@ours.name], ids.map { |id| tube_of(id) }.uniq
    end

    it "should not wait for a thread that's using a tube" do
      @ours.put('ours')
      @beanstalk.connection.hold_tube do
        assert Thread.new { @theirs.put('theirs') }.join(5), "the put waited"
      end
    end

    it "should ask again after a reconnect, and go by the answer" do
      @ours.put('ours')
      override_batch_limits(@beanstalk, :put_tube => false) # rolled back, say
      lines = record_lines
      id = @ours.put('ours')[:id]

      assert_equal ["use #{@ours.name}", 'put 65536 0 120 4'], lines
      assert_equal @ours.name, tube_of(id)
    end

    it "should not name the tube on a socket another server may be behind" do
      limits = @beanstalk.connection.batch_limits
      @beanstalk.reconnect!
      assert_sends_nothing do
        assert_nil @beanstalk.connection.send(:_put_naming_tube, @ours.name, '65536 0 120 1', 'x', limits)
      end
    end

    it "should refuse a tube name that would add to the put" do
      ['a con:b', 'a b', '', '-a', 'a' * 201, 'é'].each do |name|
        tube = @beanstalk.tubes[name]
        assert_raises(Tuber::InvalidTubeName, name) { tube.put('x') }
        assert_raises(Tuber::InvalidTubeName, name) { tube.put_batch([['x']]) }
      end
      assert_equal @ours.name, tube_of(@ours.put('ours')[:id]) # still in step
    end
  end

  it "should send a use, and no tag, to any other server" do
    override_batch_limits(@beanstalk, :put_tube => false)
    lines = record_lines
    ids = [@ours.put('ours')[:id], @ours.put('ours')[:id]]

    assert_equal ["use #{@ours.name}", 'put 65536 0 120 4', 'put 65536 0 120 4'], lines
    assert_equal [@ours.name] * 2, ids.map { |id| tube_of(id) }
  end

  it "should let another thread put after a put that raised" do
    too_big = 'x' * (@beanstalk.stats.max_job_size + 1)
    assert_raises(Tuber::JobTooBigError) { @ours.put(too_big) }

    assert_equal @theirs.name, tube_of(Thread.new { @theirs.put('theirs')[:id] }.value)
  end
end
