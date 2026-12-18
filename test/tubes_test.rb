# frozen_string_literal: true

# test/tubes_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Tubes do
  describe "for #find" do
    before do
      @beanstalk  = stub
      @tubes = Tuber::Tubes.new(@beanstalk)
    end

    it("should return Tube obj") { assert_kind_of Tuber::Tube, @tubes.find(:foo) }
    it("should return Tube name") { assert_equal "foo", @tubes.find(:foo).name }
    it("should support hash syntax") { assert_equal "bar", @tubes["bar"].name }
  end # find

  describe "for #use" do
    before do
      @beanstalk = Tuber.new(tuber_address)
    end

    it "should switch to used tube for valid name" do
      Tuber::Tube.new(@beanstalk, 'some_name')
      @beanstalk.tubes.use('some_name')
      assert_equal 'some_name', @beanstalk.tubes.used.name
    end

    it "should raise for invalid tube name" do
      assert_raises(Tuber::InvalidTubeName) { @beanstalk.tubes.use('; ') }
    end

    it "should take a name of every character tuber allows" do
      @beanstalk.tubes.use('a-+/;.$_()Z9')
      assert_equal 'a-+/;.$_()Z9', @beanstalk.tubes.used.name
    end
  end # use

  # A name with a space or a CRLF would end it early, and the rest would run
  # as an argument, or as a command of its own: `use jobs\r\nflush-tube
  # default` emptied the default tube. So would any other name, a group's or
  # a job's id, in a command without a body.
  describe "for a name that would break the command line" do
    before do
      @beanstalk = Tuber.new(tuber_address)
      @tubes = @beanstalk.tubes
    end

    breaking = ["jobs\r\nflush-tube default", "jobs default", "jobs\n", "a\tb", "a\x00b"]

    it "refuses it as a tube to use, watch or ignore, sending nothing" do
      breaking.each do |name|
        assert_sends_nothing do
          assert_raises(Tuber::InvalidTubeName, name) { @tubes.use(name) }
          assert_raises(Tuber::InvalidTubeName, name) { @tubes.watch(name) }
          assert_raises(Tuber::InvalidTubeName, name) { @tubes.watch!(name) }
          assert_raises(Tuber::InvalidTubeName, name) { @tubes.ignore(name) }
        end
      end
      assert_equal 'default', @tubes.used.name
      assert_equal %w[default], @tubes.watched.map(&:name)
    end

    it "sends none of the tubes to watch or ignore when one is refused" do
      assert_sends_nothing do
        assert_raises(Tuber::InvalidTubeName) { @tubes.watch('good', 'bad one') }
        assert_raises(Tuber::InvalidTubeName) { @tubes.ignore('default', 'bad one') }
      end
      assert_equal %w[default], @tubes.watched.map(&:name)
    end

    it "refuses it in a tube's own commands, sending nothing" do
      tube = @tubes["jobs\r\nflush-tube default"]
      @beanstalk.connection.batch_limits # a put's first asks for the server's stats
      assert_sends_nothing do
        [-> { tube.stats }, -> { tube.pause(1) }, -> { tube.flush }, -> { tube.flush_buried },
         -> { tube.kick_buried(1) }, -> { tube.list_buried }, -> { tube.stats_idp('a') },
         -> { tube.put('x') }, -> { tube.put_batch([['x']]) }, -> { tube.peek(:ready) },
         -> { tube.kick(1) }, -> { tube.reserve(0) }, -> { tube.clear }].each do |command|
          assert_raises(Tuber::InvalidTubeName) { command.call }
        end
      end
    end

    it "refuses it as a group, sending nothing" do
      assert_sends_nothing do
        assert_raises(ArgumentError) { @tubes.stats_group("batch-1\r\nflush-tube default") }
        assert_raises(ArgumentError) { @tubes.stats_group("batch 1") }
      end
    end

    it "refuses a line break in any command without a body, sending nothing" do
      assert_sends_nothing do
        ["peek 1\r\nflush-tube default", "stats\r\n", "reserve-with-timeout 1\nflush-tube default"].each do |command|
          err = assert_raises(ArgumentError, command) { @beanstalk.connection.transmit(command) }
          assert_match(/a line break would end it early/, err.message)
        end
        assert_raises(ArgumentError) { @beanstalk.jobs.find("1\r\nflush-tube default") }
      end
    end
  end # a name that would break the command line

  describe "for #watch & #watched" do
    before do
      @beanstalk = Tuber.new(tuber_address)
    end

    it 'should watch specified tubes' do
      @beanstalk.tubes.watch('foo')
      @beanstalk.tubes.watch('bar')
      assert_equal ['default', 'foo', 'bar'].sort, @beanstalk.tubes.watched.map(&:name).sort
    end

    it 'should raise invalid name for bad tube' do
      assert_raises(Tuber::InvalidTubeName) { @beanstalk.tubes.watch('; ') }
    end

    it 'should keep the names and weights of tubes named like numbers or booleans' do
      require_tuber!
      @beanstalk.tubes.watch('123', weight: 5)
      @beanstalk.tubes.watch('yes')

      assert_equal %w[123 default yes], @beanstalk.tubes.watched.map(&:name).sort
      # tubes_watched held 123 as an Integer, which dropped its weight, so a
      # reconnect replayed it unweighted.
      assert_equal %w[123 default yes], @beanstalk.connection.tubes_watched.sort
      assert_equal({ '123' => 5 }, @beanstalk.connection.tube_weights)
    end
  end # watch! & watched

  describe "for #all" do
    before do
      @beanstalk = Tuber.new(tuber_address)
      @beanstalk.tubes.find('foo').put 'bar'
      @beanstalk.tubes.find('bar').put 'foo'
    end

    it 'should retrieve all tubes' do
      ['default', 'foo', 'bar'].each do |t|
        assert @beanstalk.tubes.all.map(&:name).include?(t)
      end
    end

    it 'should name tubes exactly as the server lists them' do
      # YAML read `- 123` as 123 and `- yes` as true, so `yes` came back as
      # a tube named "true".
      names = %w[123 yes 0x1F]
      names.each { |name| @beanstalk.tubes.find(name).put 'named' }

      listed = @beanstalk.connection.transmit('list-tubes')[:body]
      names.each { |name| assert_includes listed, name }
      assert listed.all? { |name| name.is_a?(String) }, listed.inspect
      names.each { |name| assert_includes @beanstalk.tubes.all.map(&:name), name }
    ensure
      names.each { |name| @beanstalk.tubes.find(name).clear }
    end
  end # all

  describe "for Enumerable" do
    before do
      @beanstalk = Tuber.new(tuber_address)
      @beanstalk.tubes.find('foo').put 'bar'
      @beanstalk.tubes.find('bar').put 'foo'
    end

    it 'should map tubes' do
      ['default', 'foo', 'bar'].each do |t|
        assert @beanstalk.tubes.map(&:name).include?(t)
      end
    end
  end

  describe "for #used" do
    before do
      @beanstalk = Tuber.new(tuber_address)
      @beanstalk.tubes.use('foo')
      @beanstalk.tubes.use('bar')
    end

    it 'should retrieve used tube' do
      assert_equal 'bar', @beanstalk.tubes.used.name
    end

    it 'should support dashed tubes' do
      @beanstalk.tubes.use('der-bam')
      assert_equal 'der-bam', @beanstalk.tubes.used.name
    end
  end # used

  describe "for #watch!" do
    before do
      @beanstalk = Tuber.new(tuber_address)
    end

    it 'should watch specified tubes' do
      @beanstalk.tubes.watch!(:foo)
      @beanstalk.tubes.watch!('bar')
      assert_equal ['bar'].sort, @beanstalk.tubes.watched.map(&:name).sort
    end
  end # watch!

  describe "for #ignore" do
    before do
      @beanstalk = Tuber.new(tuber_address)
    end

    it 'should ignore specified tubes' do
      @beanstalk.tubes.watch('foo')
      @beanstalk.tubes.watch('bar')
      @beanstalk.tubes.ignore('foo')
      assert_equal ['default', 'bar'].sort, @beanstalk.tubes.watched.map(&:name).sort
    end
  end # ignore

  describe "for #watch with weight" do
    before do
      @beanstalk = stub
      @connection = stub(tubes_watched: ['default'])
      @beanstalk.stubs(:connection).returns(@connection)
      @tubes = Tuber::Tubes.new(@beanstalk)
    end

    it 'should send watch command with weight' do
      @connection.expects(:transmit).with("watch foo 4").returns({status: "WATCHING", id: "2"})
      @connection.expects(:add_to_watched).with("foo", 4)
      @tubes.watch('foo', weight: 4)
    end

    it 'should send watch command without weight by default' do
      @connection.expects(:transmit).with("watch foo").returns({status: "WATCHING", id: "2"})
      @connection.expects(:add_to_watched).with("foo", nil)
      @tubes.watch('foo')
    end
  end # watch with weight

  describe "for #reserve_mode" do
    before do
      @beanstalk = stub
      @connection = stub
      @beanstalk.stubs(:connection).returns(@connection)
      @tubes = Tuber::Tubes.new(@beanstalk)
    end

    it 'should send reserve-mode weighted command' do
      @connection.expects(:transmit).with("reserve-mode weighted").returns({status: "USING", id: "weighted"})
      @connection.expects(:reserve_mode=).with(:weighted)
      @tubes.reserve_mode(:weighted)
    end

    it 'should send reserve-mode fifo command' do
      @connection.expects(:transmit).with("reserve-mode fifo").returns({status: "USING", id: "fifo"})
      @connection.expects(:reserve_mode=).with(:fifo)
      @tubes.reserve_mode(:fifo)
    end

    it 'should record the mode on the connection so a reconnect can replay it' do
      require_tuber!
      client = Tuber.new(tuber_address)
      begin
        client.tubes.reserve_mode(:weighted)
        assert_equal :weighted, client.connection.reserve_mode
      ensure
        client.close
      end
    end
  end # reserve_mode

  describe "for #reserve" do
    before do
      @beanstalk  = Tuber.new(tuber_address)
      @tube  = @beanstalk.tubes.find 'tube'
      @time = Time.now.to_i
      @tube.put "foo reserve #{@time}"
    end

    it("should reserve job") do
      @beanstalk.tubes.watch 'tube'
      job = @beanstalk.tubes.reserve
      assert_equal "foo reserve #{@time}", job.body
      job.delete
    end

    it("should reserve job with block") do
      @beanstalk.tubes.watch 'tube'
      job = nil
      @beanstalk.tubes.reserve { |j| job = j; job.delete }
      assert_equal "foo reserve #{@time}", job.body
    end

    it("should reserve job with block and timeout") do
      @beanstalk.tubes.watch 'tube'
      job = nil
      @beanstalk.tubes.reserve(0)  { |j| job = j; job.delete }
      assert_equal "foo reserve #{@time}", job.body
    end

    it "should raise TimedOutError with timeout" do
      @beanstalk.tubes.watch 'tube'
      @beanstalk.tubes.reserve(0)  { |j| job = j; job.delete }
      assert_raises(Tuber::TimedOutError) { @beanstalk.tubes.reserve(0) }
    end

    it "should raise DeadlineSoonError with ttr 1" do
      @tube.reserve.delete
      @tube.put "foo reserve #{@time}", :ttr => 1
      @beanstalk.tubes.watch 'tube'
      @beanstalk.tubes.reserve
      assert_raises(Tuber::DeadlineSoonError) { @beanstalk.tubes.reserve(0) }
    end

  end # reserve

  describe "for #reserve_batch" do
    before do
      require_tuber!
      @beanstalk = Tuber.new(tuber_address)
      @tube = @beanstalk.tubes.find 'batch_tube'
    end

    it "should return empty array on empty queue" do
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(5)
      assert_equal 0, jobs.size
    end

    it "should reserve 1 job" do
      @tube.put "batch job 1"
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(1)
      assert_equal 1, jobs.size
      assert_kind_of Tuber::Job, jobs.first
      assert_equal "batch job 1", jobs.first.body
      jobs.each(&:delete)
    end

    it "should reserve N jobs" do
      3.times { |i| @tube.put "batch job #{i}" }
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(3)
      assert_equal 3, jobs.size
      jobs.each do |job|
        assert_kind_of Tuber::Job, job
        job.delete
      end
    end

    it "should return partial results when fewer available than requested" do
      2.times { |i| @tube.put "partial job #{i}" }
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(10)
      assert_equal 2, jobs.size
      jobs.each(&:delete)
    end

    it "should return deletable jobs" do
      @tube.put "deletable job"
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(1)
      assert_equal 1, jobs.size
      jobs.first.delete
      assert_raises(Tuber::NotFoundError) { jobs.first.stats }
    end

    it "should return empty array when long-poll times out" do
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(5, 1)
      assert_equal 0, jobs.size
    end

    it "should drain ready jobs with a positive timeout" do
      2.times { |i| @tube.put "timeout job #{i}" }
      @beanstalk.tubes.watch! 'batch_tube'
      jobs = @beanstalk.tubes.reserve_batch(10, 1)
      assert_equal 2, jobs.size
      jobs.each(&:delete)
    end

    it "should block until a job arrives within the timeout" do
      @beanstalk.tubes.watch! 'batch_tube'
      Thread.new do
        sleep 0.2
        producer = Tuber.new(tuber_address)
        producer.tubes.find('batch_tube').put "delayed job"
        producer.close
      end
      jobs = @beanstalk.tubes.reserve_batch(5, 3)
      assert_equal 1, jobs.size
      assert_equal "delayed job", jobs.first.body
      jobs.each(&:delete)
    end
  end # reserve_batch
  describe "for #reserve_job" do
    before do
      @beanstalk = Tuber.new(tuber_address)
      @tube = @beanstalk.tubes.find 'reserve_job_tube'
      @time = Time.now.to_i
      @tube.put "reserve_job test #{@time}"
    end

    it "should reserve a specific job by id" do
      job_id = @tube.peek(:ready).id
      job = @beanstalk.tubes.reserve_job(job_id)
      assert_kind_of Tuber::Job, job
      assert_equal job_id, job.id
      assert_equal "reserve_job test #{@time}", job.body
      job.delete
    end

    it "should return nil for non-existent job" do
      result = @beanstalk.tubes.reserve_job(999999999)
      assert_nil result
    end
  end # reserve_job

  describe "for #stats_group" do
    before do
      require_tuber!
      @beanstalk = Tuber.new(tuber_address)
      @tube = @beanstalk.tubes.find 'stats_group_tube'
      @group_name = "test_group_#{Time.now.to_i}"
      2.times { @tube.put "group job", grp: @group_name }
    end

    it "should return stats for a group" do
      stats = @beanstalk.tubes.stats_group(@group_name)
      assert_equal @group_name, stats.name
      assert_equal 2, stats.ready
      assert_equal 0, stats.reserved
      assert_equal 0, stats.buried
    end

    it "should raise NotFoundError for non-existent group" do
      assert_raises(Tuber::NotFoundError) { @beanstalk.tubes.stats_group("nonexistent_group_xyz") }
    end

    it "should list the ids of the group's buried jobs, oldest bury first" do
      require_buried_jobs!
      group = "buried_jobs_#{Process.pid}_#{rand(1_000_000)}"
      first, second = 2.times.map { @tube.put("group job", grp: group)[:id].to_i }

      assert_equal [], @beanstalk.tubes.stats_group(group).buried_jobs

      [second, first].each { |id| @beanstalk.tubes.reserve_job(id).bury }
      stats = @beanstalk.tubes.stats_group(group)
      assert_equal [second, first], stats.buried_jobs
      assert_equal 2, stats.buried
    end
  end # stats_group

  describe "for #list_groups" do
    before do
      require_list_groups!
      @beanstalk = Tuber.new(tuber_address)
      @tube = @beanstalk.tubes.find 'list_groups_tube'
      @group_name = "list_group_#{Process.pid}_#{rand(1_000_000)}"
    end

    it "should list a group until its last job is deleted" do
      refute_includes @beanstalk.tubes.list_groups, @group_name

      jobs = Array.new(2) { @beanstalk.jobs.find(@tube.put("group job", grp: @group_name)[:id]) }
      assert_includes @beanstalk.tubes.list_groups, @group_name

      jobs[0].delete
      assert_includes @beanstalk.tubes.list_groups, @group_name
      jobs[1].delete
      refute_includes @beanstalk.tubes.list_groups, @group_name
    end

    it "should list a group by the jobs waiting on it" do
      first = @beanstalk.jobs.find(@tube.put("first", grp: @group_name)[:id])
      @tube.put "after", aft: @group_name

      waiting = @beanstalk.tubes.list_groups.select { |g| @beanstalk.tubes.stats_group(g).waiting_jobs > 0 }
      assert_includes waiting, @group_name
    ensure
      first.delete if first
    end

    it "should return names as Strings, whatever they look like" do
      job = @beanstalk.jobs.find(@tube.put("group job", grp: "20261210")[:id])
      assert_includes @beanstalk.tubes.list_groups, "20261210"
    ensure
      job.delete if job
    end
  end # list_groups
end # Tuber::Tubes
