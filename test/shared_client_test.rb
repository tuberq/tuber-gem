# frozen_string_literal: true

require File.expand_path('../test_helper', __FILE__)

# Several threads putting through one client. The tube a put goes to is the
# connection's, set by the `use` before it, so nothing else may come between
# the two.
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

  it "should let another thread put after a put that raised" do
    too_big = 'x' * (@beanstalk.stats.max_job_size + 1)
    assert_raises(Tuber::JobTooBigError) { @ours.put(too_big) }

    assert_equal @theirs.name, tube_of(Thread.new { @theirs.put('theirs')[:id] }.value)
  end
end
