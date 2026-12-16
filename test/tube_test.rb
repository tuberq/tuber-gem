# frozen_string_literal: true

# test/tube_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Tube do
  before do
    @beanstalk = Tuber.new(tuber_address)
    @tube = Tuber::Tube.new(@beanstalk, 'baz')
  end

  describe "for #put" do
    before do
      @time = Time.now.to_i
    end

    it "should insert a job" do
      @tube.put "bar put #{@time}"
      assert_equal "bar put #{@time}", @tube.peek(:ready).body
      assert_equal 120, @tube.peek(:ready).ttr
      assert_equal 65536, @tube.peek(:ready).pri
      assert_equal 0, @tube.peek(:ready).delay
    end

    it "should insert a delayed job" do
      @tube.put "delayed put #{@time}", :delay => 1
      assert_equal "delayed put #{@time}", @tube.peek(:delayed).body
    end

    it "should support custom serializer" do
      Tuber.configure.job_serializer = lambda { |b| JSON.dump(b) }
      @tube.put({ foo: "bar"})
      assert_equal '{"foo":"bar"}', @tube.peek(:ready).body
    end

    it "sends a body that isn't valid in its own encoding as the bytes it is" do
      # Such as File.read of an image, tagged UTF-8. put_batch took it, and
      # put raised ArgumentError: invalid byte sequence in UTF-8.
      body = "\xff\xfe\x00image".dup.force_encoding(Encoding::UTF_8)
      id = @tube.put(body)[:id]
      assert_equal body.b, @beanstalk.jobs.find(id).body.b
    end

    it "sends a body in an encoding ASCII can't mix with as the bytes it is" do
      # It raised Encoding::CompatibilityError building the command.
      body = "café".encode(Encoding::UTF_16LE)
      id = @tube.put(body)[:id]
      assert_equal body.b, @beanstalk.jobs.find(id).body.b
    end

    it "refuses a tag value that would run as commands, sending nothing" do
      bystander = @tube.put("bystander")[:id]
      sent = record_commands

      err = assert_raises(ArgumentError) { @tube.put "xyz", idp: "x\r\nAAA\r\ndelete #{bystander}" }
      assert_match(/invalid idp: key/, err.message)
      assert_raises(ArgumentError) { @tube.put "xyz", con: ["db", "3\r\ndelete #{bystander}"] }
      assert_raises(ArgumentError) { @tube.put "xyz", pri: "1 0 60 3\r\ndelete #{bystander}\r\nput 1" }

      assert_empty sent
      assert_equal "bystander", @beanstalk.jobs.find(bystander).body
    end

    it "refuses whatever tuber would refuse in a tag, sending nothing" do
      sent = record_commands
      [
        { idp: "two words" }, { idp: "" }, { idp: "-dash-first" }, { idp: "a" * 201 }, { idp: "a:b" },
        { idp: "café" }, { idp: ["k", -1] }, { idp: ["k", 1, 2] }, { con: ["db", 0] }, { con: "" },
        { idp: ["k", :until_deleted] }, { idp: ["k", nil] }, { idp: ["two words", :until_reserved] },
        { idp: ["k", "until-reserved\r\ndelete 1"] }, { con: ["db", :until_reserved] }, { con: ["db", 1, 2] },
        { rate: "two words" }, { rate: "" }, { rate: "a:500" }, { rate: "x\r\ndelete 1" },
        { grp: "tab\tbed" }, { aft: "new\nline" }, { grp: "self", aft: "self" },
        { pri: -1 }, { delay: 1.5 }, { ttr: 2**32 }, { ttr: "" },
      ].each do |options|
        assert_raises(ArgumentError, options.inspect) { @tube.put "body", options }
      end
      assert_empty sent
    end

    after do
      Tuber::Connection.any_instance.unstub(:transmit)
      Tuber.configure.job_serializer = lambda { |b| b }
    end
  end # put

  describe "for #peek" do
    before do
      @time = Time.now.to_i
    end

    it "should peek delayed" do
      @tube.put "foo delay #{@time}", :delay => 1
      assert_equal "foo delay #{@time}", @tube.peek(:delayed).body
    end

    it "should peek ready" do
      @tube.put "foo ready #{@time}", :delay => 0
      assert_equal "foo ready #{@time}", @tube.peek(:ready).body
    end

    it "should peek buried" do
      @tube.put "foo buried #{@time}"
      @tube.reserve.bury

      assert_equal "foo buried #{@time}", @tube.peek(:buried).body
    end

    it "should return nil for empty peek" do
      assert_nil @tube.peek(:buried)
    end

    it "supports valid JSON" do
      json = '{ "foo" : "bar" }'
      @tube.put(json)
      assert_equal 'bar', JSON.parse(@tube.peek(:ready).body)['foo']
    end

    it "supports non valid JSON" do
      json = '{"message":"hi"}'
      @tube.put(json)
      assert_equal 'hi', JSON.parse(@tube.peek(:ready).body)['message']
    end

    it "supports passing crlf through" do
      @tube.put("\r\n")
      assert_equal "\r\n", @tube.peek(:ready).body
    end

    it "supports passing any byte value through" do
      bytes = (0..255).to_a.pack("c*")
      @tube.put(bytes)
      assert_equal bytes, @tube.peek(:ready).body
    end

    it "should support custom parser" do
      Tuber.configure.job_parser = lambda { |b| JSON.parse(b) }
      json = '{"message": "hi: there! this: is a long message"}'
      @tube.put(json)
      assert_equal 'hi: there! this: is a long message', @tube.peek(:ready).body['message']
    end

    after do
      Tuber.configure.job_parser = lambda { |b| b }
    end
  end # peek

  describe "for #reserve" do
    before do
      @time = Time.now.to_i
      @json = %Q&{ "foo" : "#{@time} bar" }&
      @tube.put @json
    end

    it "should reserve job" do
      @job = @tube.reserve
      assert_equal "#{@time} bar", JSON.parse(@job.body)['foo']
      @job.delete
    end

    it "should reserve job with block" do
      job = nil
      @tube.reserve { |j| job = j; job.delete }
      assert_equal "#{@time} bar", JSON.parse(job.body)['foo']
    end

    it "should support custom parser" do
      Tuber.configure.job_parser = lambda { |b| JSON.parse(b) }
      @job = @tube.reserve
      assert_equal "#{@time} bar", @job.body['foo']
      @job.delete
    end

    after do
      Tuber.configure.job_parser = lambda { |b| b }
    end
  end # reserve

  describe "for #put with tuber tags" do
    before do
      @beanstalk = stub
      @connection = stub
      @beanstalk.stubs(:connection).returns(@connection)
      @tube = Tuber::Tube.new(@beanstalk, 'baz')
    end

    it "should append idp tag as string" do
      @connection.expects(:put).with('baz', "65536 0 120 4 idp:report", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", idp: "report"
    end

    it "should append idp tag with ttl as array" do
      @connection.expects(:put).with('baz', "65536 0 120 4 idp:report:300", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", idp: ["report", 300]
    end

    it "should append until-reserved to an idp tag, from a Symbol or a String" do
      [:until_reserved, "until_reserved", "until-reserved"].each do |held|
        @connection.expects(:put).with('baz', "65536 0 120 4 idp:report:until-reserved", "data").returns({status: "INSERTED", id: "1"})
        @tube.put "data", idp: ["report", held]
      end
    end

    it "should say what an idp pair takes when it's given something else" do
      @connection.expects(:put).never
      error = assert_raises(ArgumentError) { @tube.put "data", idp: ["report", :until_deleted] }
      assert_match(/invalid idp: :until_deleted: a whole number.* or :until_reserved\z/, error.message)
    end

    it "should append con tag as string" do
      @connection.expects(:put).with('baz', "65536 0 120 4 con:db", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", con: "db"
    end

    it "should append con tag with limit as array" do
      @connection.expects(:put).with('baz', "65536 0 120 4 con:db:3", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", con: ["db", 3]
    end

    it "should append rate tag" do
      @connection.expects(:put).with('baz', "65536 0 120 4 rate:shopify", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", rate: "shopify"
    end

    it "should say where the number goes when rate is given one" do
      @connection.expects(:put).never
      error = assert_raises(ArgumentError) { @tube.put "data", rate: ["shopify", 500] }
      assert_match(/invalid rate:.*Rates#set/, error.message)
    end

    it "should append grp tag" do
      @connection.expects(:put).with('baz', "65536 0 120 4 grp:batch-1", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", grp: "batch-1"
    end

    it "should append aft tag" do
      @connection.expects(:put).with('baz', "65536 0 120 4 aft:batch-0", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", aft: "batch-0"
    end

    it "should append all five tags" do
      @connection.expects(:put).with('baz', "65536 0 120 4 idp:key:60 con:db:2 rate:api grp:g1 aft:g0", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", idp: ["key", 60], con: ["db", 2], rate: "api", grp: "g1", aft: "g0"
    end

    it "should send plain put without tags" do
      @connection.expects(:put).with('baz', "65536 0 120 4", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data"
    end

    it "takes every key tuber takes" do
      long = "k" * 200
      @connection.expects(:put)
                 .with('baz', "65536 0 120 4 idp:Az09+/;.$_()-x:0 con:#{long} grp:sym aft:42", "data")
                 .returns({status: "INSERTED", id: "1"})
      @tube.put "data", idp: ["Az09+/;.$_()-x", 0], con: long, grp: :sym, aft: 42
    end

    it "takes numbers as anything that prints as a whole number" do
      duration = Struct.new(:seconds) { def to_s; seconds.to_s; end } # like ActiveSupport::Duration
      @connection.expects(:put).with('baz', "5 300 4294967295 4 con:db:2", "data").returns({status: "INSERTED", id: "1"})
      @tube.put "data", pri: "5", delay: duration.new(300), ttr: 2**32 - 1, con: ["db", "2"]
    end
  end # put with tuber tags

  describe "for #pause" do
    before do
      @time = Time.now.to_i
      @tube = Tuber::Tube.new(@beanstalk, 'bam')
      @tube.put "foo pause #{@time}"
    end

    it "should allow tube pause" do
      assert_equal 0, @tube.stats.pause
      @tube.pause(1)
      assert_equal 1, @tube.stats.pause
    end
  end # pause

  describe "for #stats" do
    before do
      @time = Time.now.to_i
      @tube.put "foo stats #{@time}"
      @stats = @tube.stats
    end

    it "should return total number of jobs in tube" do
      assert_equal 1, @stats['current_jobs_ready']
      assert_equal 0, @stats.current_jobs_delayed
    end

    it "should raise error for empty tube" do
      assert_raises(Tuber::NotFoundError) { @beanstalk.tubes.find('fake_tube').stats }
    end
  end # stats

  describe "for #stats of duplicate puts" do
    it "counts them by the state of the job they matched" do
      require_tuber!
      tube = @beanstalk.tubes.find("dups-#{rand(10**9)}")
      3.times { tube.put "once", idp: "once" }
      stats = tube.stats
      assert_equal [2, 0], [stats.total_deduped_ready, stats.total_deduped_buried]
      refute_includes stats.keys, 'total_idp_dedups_ready'
      tube.clear
    end
  end # stats of duplicate puts

  describe "for #stats of how long jobs wait and run" do
    before do
      require_tube_times!
      # Its own tube each time: the counts are of every job since the tube
      # was created.
      @tube = @beanstalk.tubes.find("times_test_#{Process.pid}_#{rand(1_000_000)}")
    end

    it "should count the jobs that started or finished within each time" do
      @tube.put "quick"
      @tube.reserve.delete
      # Keeps the tube, as Tuber drops one with no jobs or watchers.
      @tube.put "next"
      stats = @tube.stats

      assert_equal 1, stats.time_ready_samples
      %w[time_ready_within time_reserved_within time_total_within].each do |name|
        assert_equal 1, stats[name][30], name
        assert_equal 1, stats[name][86400], name
        assert_includes stats[name].keys, 0.5, name
      end
      assert_kind_of Float, stats.time_ready_p95
    end

    it "should have the groups the run times fall into, and their shares" do
      @tube.put "nothing has run"
      assert_equal({}, @tube.stats.time_reserved_groups)

      @tube.reserve.delete
      @tube.put "next"
      groups = @tube.stats.time_reserved_groups
      assert_equal [1], groups.values
      assert_kind_of Numeric, groups.keys.first
      assert_equal 1, @tube.stats.time_reserved_recent.values.inject(:+)
    end
  end # stats of how long jobs wait and run

  describe "for a put with the idp: key of a buried job" do
    before { @tube = @beanstalk.tubes["gemtest.idp-buried.#{rand(1 << 30)}"] }
    after { @tube.flush if @server_kicks }

    it "says the job was kicked" do
      require_put_kicks_buried!
      @server_kicks = true
      id = @tube.put("poll", idp: "poll")[:id]
      @tube.reserve(2).bury

      assert_equal({ status: "INSERTED", id: id, state: "KICKED" },
                   @tube.put("poll again", idp: "poll").slice(:status, :id, :state))
      assert_equal "poll", @tube.reserve(2).body # its own body, not the new put's
    end
  end

  describe "for idp: with :until_reserved" do
    before do
      require_until_reserved!
      @tube = @beanstalk.tubes["gemtest.until-reserved.#{rand(1 << 30)}"]
      @until_reserved = { idp: ["product-7", :until_reserved] }
    end

    after { @tube.flush if @until_reserved }

    it "queues one more job while one runs, and no more than that" do
      first = @tube.put("7", @until_reserved)
      assert_equal "READY", @tube.put("7", @until_reserved)[:state]

      running = @tube.reserve(2)
      assert_equal first[:id], running.id

      second = @tube.put("7", @until_reserved)
      refute_equal first[:id], second[:id]
      assert_nil second[:state]
      3.times { assert_equal [second[:id], "READY"], @tube.put("7", @until_reserved).values_at(:id, :state) }
      assert_equal [1, 1], [@tube.stats.current_jobs_reserved, @tube.stats.current_jobs_ready]
    end

    it "does the same through put_batch" do
      pair = ["7", @until_reserved]
      first, again = @tube.put_batch([pair, pair])
      assert_equal [first[:id], "READY"], again.values_at(:id, :state)

      @tube.reserve(2)
      second, again = @tube.put_batch([pair, pair])
      refute_equal first[:id], second[:id]
      assert_equal [nil, second[:id], "READY"], [second[:state], *again.values_at(:id, :state)]
    end

    it "gives a released job its key back" do
      first = @tube.put("7", @until_reserved)
      job = @tube.reserve(2)
      job.release
      assert_equal [first[:id], "READY"], @tube.put("7", @until_reserved).values_at(:id, :state)
    end

    it "says in the job's stats what ends its hold on the key" do
      @tube.put("7", @until_reserved)
      @tube.put("8", idp: ["product-8", 60])
      @tube.put("9")

      assert_equal "reserved", @tube.stats_idp("product-7").idempotency_until
      assert_equal "deleted", @tube.stats_idp("product-8").idempotency_until
      jobs = Array.new(3) { @tube.reserve(2) }
      assert_equal ["reserved", "deleted", nil], jobs.map { |job| job.stats.idempotency_until }
      assert_equal ["reserved", "deleted", nil], jobs.map { |job| job.reserve_stats.idempotency_until }
      assert_nil @tube.stats_idp("product-7") # it's reserved, so a put would queue another
      assert_equal "reserved", @tube.stats_idp("product-8").state
    end
  end # until_reserved

  describe "for an idp: duplicate with another grp:" do
    before do
      require_until_reserved! # they came together
      @tube = @beanstalk.tubes["gemtest.several-groups.#{rand(1 << 30)}"]
      @lists = Array.new(2) { |i| "list-#{i}-#{rand(1 << 30)}" }
    end

    after { @tube.flush if @lists }

    it "adds the group to the job, and its stats have them all" do
      id = @tube.put("book", idp: "book-9", grp: @lists[0])[:id]
      assert_equal [id, "READY"], @tube.put("book", idp: "book-9", grp: @lists[1]).values_at(:id, :state)

      stats = @beanstalk.jobs.find(id).stats
      assert_equal @lists, stats.groups
      assert_equal [@lists[0], 2], [stats.group, stats.group_count]

      alone = @beanstalk.jobs.find(@tube.put("no group")[:id]).stats
      assert_equal [[], nil, 0], [alone.groups, alone.group, alone.group_count]
    end

    it "raises when the groups would wait on each other, changing nothing" do
      @tube.put("other", grp: @lists[1]) # so that the next is held
      id = @tube.put("book", idp: "book-9", grp: @lists[0], aft: @lists[1])[:id]
      assert_raises(Tuber::BadFormatError) { @tube.put("book", idp: "book-9", grp: @lists[1]) }
      assert_equal [@lists[0]], @beanstalk.jobs.find(id).stats.groups
    end
  end # several groups

  describe "for #stats_idp" do
    before do
      require_list_groups!
      @tube = @beanstalk.tubes.find('stats_idp_test')
      @key = "idp-#{Process.pid}-#{rand(1_000_000)}"
    end

    it "should be nil for a key that names no job" do
      assert_nil @tube.stats_idp(@key)
      assert_nil @beanstalk.tubes.find('stats_idp_no_such_tube').stats_idp(@key)
    end

    it "should show a queued job, and nil once it's deleted" do
      id = @tube.put("job", idp: @key)[:id]

      stats = @tube.stats_idp(@key)
      assert_equal id.to_i, stats.id
      assert_equal 'ready', stats.state
      assert_equal 0, stats.cooldown_left
      assert_equal 'stats_idp_test', stats.tube
      assert_equal @key, stats.key

      @beanstalk.jobs.find(id).delete
      assert_nil @tube.stats_idp(@key)
    end

    it "should show the time left on a key in cooldown" do
      id = @tube.put("job", idp: [@key, 60])[:id]
      @beanstalk.jobs.find(id).delete

      stats = @tube.stats_idp(@key)
      assert_equal id.to_i, stats.id
      assert_equal 'deleted', stats.state
      assert_includes 55..60, stats.cooldown_left
    end

    it "should look only in its own tube" do
      id = @tube.put("job", idp: @key)[:id]
      other = @beanstalk.tubes.find('stats_idp_other')
      other.put("job")

      assert_nil other.stats_idp(@key)
    ensure
      @beanstalk.jobs.find(id)&.delete if id
    end

    it "should keep a key that looks like a number as text" do
      id = @tube.put("job", idp: "20261210")[:id]
      assert_equal "20261210", @tube.stats_idp("20261210").key
    ensure
      @beanstalk.jobs.find(id)&.delete if id
    end

    it "should refuse a key tuber wouldn't take, sending nothing" do
      assert_sends_nothing do
        assert_raises(ArgumentError) { @tube.stats_idp("two words") }
        assert_raises(ArgumentError) { @tube.stats_idp(["key", 60]) }
      end
    end
  end # stats_idp

  describe "for #kick" do
    before do
      @time, @time2 = 2.times.map { Time.now.to_i }
      @tube.put "kick #{@time}"
      @tube.put "kick #{@time2}"

      2.times.map { @tube.reserve.bury }
    end

    it "should kick 2 buried jobs" do
      assert_equal 2, @tube.stats.current_jobs_buried
      @tube.kick(2)
      assert_equal 0, @tube.stats.current_jobs_buried
      assert_equal 2, @tube.stats.current_jobs_ready
    end
  end # kick

  describe "for #list_buried and #kick_buried" do
    before do
      require_bury_reasons! # they came together
      @bad = @beanstalk.tubes["gemtest.buried.#{rand(1 << 30)}"]
    end

    after { @bad.flush if @bad }

    # Buries a job for each reason, in order. Returns the jobs' ids.
    def bury_for(*reasons)
      reasons.map do |reason|
        @bad.put reason.to_s
        job = @bad.reserve(2)
        job.bury(reason ? { reason: reason } : {})
        job.id.to_i
      end
    end

    it "lists buried jobs with their stats, the longest buried first" do
      started = Time.now - 1
      ids = bury_for('KeyError', nil)
      @bad.put 'ready, so not listed'

      first, second = @bad.list_buried

      assert_equal ids, [first.id, second.id]
      assert_equal ['KeyError', nil], [first.bury_reason, second.bury_reason]
      assert_equal [@bad.name, 1, 1], [first.tube, first.buries, first.reserves]
      assert_kind_of Time, first.buried_at
      assert first.buried_at > started && first.buried_at < second.buried_at
      assert_equal first.buried_at, @beanstalk.jobs.find(first.id).stats.buried_at
    end

    it "lists those buried for a reason, given as to a bury" do
      ids = bury_for(KeyError.new('x'), 'exit-1', '500', KeyError)
      [KeyError, KeyError.new('y'), 'KeyError', :KeyError].each do |reason|
        assert_equal [ids[0], ids[3]], @bad.list_buried(reason: reason).map(&:id)
      end
      assert_equal ['500'], @bad.list_buried(reason: 500).map(&:bury_reason) # not a number
      assert_equal [], @bad.list_buried(reason: 'Key')
    end

    it "pages by the last one's buried_at, missing and repeating none" do
      ids = bury_for(*Array.new(7, 'x'))
      seen = []
      page = @bad.list_buried(limit: 3)
      until page.empty?
        assert_operator page.size, :<=, 3
        seen.concat(page.map(&:id))
        @beanstalk.jobs.find(page.last.id).delete # the place holds without it
        page = @bad.list_buried(limit: 3, after: page.last.buried_at)
      end
      assert_equal ids, seen
    end

    it "takes after as a Time, in any zone, or a String" do
      bury_for('x')
      at = @bad.list_buried.first.buried_at
      [at, at.getlocal('+11:00'), at.iso8601(9), at.to_datetime].each do |after|
        assert_equal [], @bad.list_buried(after: after), after.inspect
      end
      [at - Rational(1, 1_000_000_000), (at - 1).iso8601].each do |after|
        assert_equal 1, @bad.list_buried(after: after).size, after.inspect
      end
    end

    it "lists and kicks none in a tube that isn't there" do
      nowhere = @beanstalk.tubes["gemtest.nowhere.#{rand(1 << 30)}"]
      assert_equal [], nowhere.list_buried
      assert_equal 0, nowhere.kick_buried(5)
    end

    it "kicks those buried for a reason and leaves the rest" do
      ids = bury_for('KeyError', 'exit-1', 'KeyError', 'KeyError')
      assert_equal 2, @bad.kick_buried(2, reason: KeyError)
      assert_equal [ids[1], ids[3]], @bad.list_buried.map(&:id)
      assert_equal 2, @bad.stats.current_jobs_ready
    end

    it "kicks the longest buried, one unless told, and no delayed job" do
      ids = bury_for('a', nil, 'b')
      @bad.put 'later', delay: 60
      assert_equal 1, @bad.kick_buried
      assert_equal ids.drop(1), @bad.list_buried.map(&:id)
      assert_equal 2, @bad.kick_buried(10)
      assert_equal 1, @bad.stats.current_jobs_delayed
    end

    it "kicks only those buried before a time, so a few at a time runs out" do
      require_put_kicks_buried!
      ids = bury_for(*Array.new(5, 'x'))
      buried = @bad.list_buried
      assert_equal 2, @bad.kick_buried(10, before: buried[2].buried_at) # not one buried at that time
      assert_equal ids.drop(2), @bad.list_buried.map(&:id)
      2.times { @bad.reserve(2).bury(reason: 'again') }

      started = @bad.list_buried.last.buried_at + 1
      sleep 1.1
      kicks = []
      while kicks.size < 10 && (kicks << @bad.kick_buried(2, before: started)).last > 0
        kicks.last.times { @bad.reserve(2).bury(reason: 'again') } # each fails again
      end
      assert_equal [2, 2, 1, 0], kicks
      assert_equal 5, @bad.list_buried.size

      assert_equal 0, @bad.kick_buried(5, before: started + 60, reason: 'x')
      assert_equal 5, @bad.kick_buried(5, before: (started + 60).iso8601, reason: 'again')
    end

    it "raises for an option tuber would refuse, sending nothing" do
      @bad.client.connection.expects(:transmit).never
      assert_raises(ArgumentError) { @bad.list_buried(reason: "a message") }
      assert_raises(ArgumentError) { @bad.list_buried(limit: "1\r\nkick 5") }
      ["yesterday", 5, "2026-12-15T14:00:00Z\r\nkick 5"].each do |after|
        assert_raises(ArgumentError) { @bad.list_buried(after: after) }
      end
      assert_raises(ArgumentError) { @bad.kick_buried(-1) }
      assert_raises(ArgumentError) { @bad.kick_buried(1, reason: "a message") }
      assert_raises(ArgumentError) { @bad.kick_buried(1, before: "yesterday") }
      @bad.client.connection.unstub(:transmit)
    end
  end # list_buried and kick_buried

  describe "for what #list_buried and #kick_buried send" do
    it "gives back a page's last time to the nanosecond, or its last job would be listed again" do
      line = "42 tube=#{@tube.name} buried-at=2026-12-15T14:03:11.482019553Z"
      connection = @beanstalk.connection
      connection.expects(:transmit).with { |command, *| command == "list-jobs #{@tube.name} buried limit=1" }
                .returns(status: "OK", body: [line])
      last = @tube.list_buried(limit: 1).last

      connection.expects(:transmit).with { |command, *|
        command == "list-jobs #{@tube.name} buried limit=1 after=2026-12-15T14:03:11.482019553Z reason=KeyError"
      }.returns(status: "OK", body: [])
      assert_equal [], @tube.list_buried(limit: 1, after: last.buried_at, reason: KeyError)
      connection.unstub(:transmit)
    end

    it "names the tube and the reason to kick" do
      connection = @beanstalk.connection
      connection.expects(:transmit).with { |command, *| command == "kick-buried #{@tube.name} 5 reason=KeyError" }
                .returns(status: "KICKED", id: "3")
      assert_equal 3, @tube.kick_buried(5, reason: KeyError.new("x"))
      connection.unstub(:transmit)
    end

    it "gives the time to kick up to, to the nanosecond" do
      connection = @beanstalk.connection
      connection.expects(:transmit).with { |command, *|
        command == "kick-buried #{@tube.name} 5 before=2026-12-15T14:03:11.482019553Z reason=KeyError"
      }.returns(status: "KICKED", id: "0")
      before = Time.utc(2026, 12, 15, 14, 3, 11 + Rational(482_019_553, 1_000_000_000))
      assert_equal 0, @tube.kick_buried(5, before: before.getlocal("+11:00"), reason: KeyError)
      connection.unstub(:transmit)
    end
  end

  describe "for #list_buried and #kick_buried on a server without them" do
    it "raises UnknownCommandError" do
      skip "the server has them" if bury_reasons?
      assert_raises(Tuber::UnknownCommandError) { @tube.list_buried }
      assert_raises(Tuber::UnknownCommandError) { @tube.kick_buried(1, reason: KeyError) }
      assert_raises(Tuber::UnknownCommandError) { @beanstalk.jobs.list_reserved }
    end
  end

  describe "for #clear" do
    @time = Time.now.to_i
    before do
      2.times { |i| @tube.put "to clear success #{i} #{@time}" }
      2.times { |i| @tube.put "to clear delayed #{i} #{@time}", :delay => 5 }
      2.times { |i| @tube.put "to clear bury #{i} #{@time}", :pri => 1 }
      @tube.reserve.bury while @tube.peek(:ready).stats['pri'] == 1
    end

    it "should clear all jobs in tube" do
      tube_counts = lambda { %w(ready buried delayed).map { |s| @tube.stats["current_jobs_#{s}"] } }
      assert_equal [2, 2, 2], tube_counts.call
      @tube.clear
      @tube.stats
      assert_equal [0, 0, 0], tube_counts.call
    end
  end # clear
  describe "for #flush" do
    before do
      require_tuber!
      @tube = Tuber::Tube.new(@beanstalk, 'flush_test')
      3.times { |i| @tube.put "flush job #{i}" }
    end

    it "should flush all jobs and return count" do
      count = @tube.flush
      assert_equal 3, count
      assert_nil @tube.peek(:ready)
    end

    it "should return 0 for empty tube" do
      @tube.flush
      count = @tube.flush
      assert_equal 0, count
    end
  end # flush

  describe "for #flush_buried" do
    before do
      require_tuber!
      @tube = Tuber::Tube.new(@beanstalk, 'flush_buried_test')
      @beanstalk.tubes.watch! 'flush_buried_test'
    end

    after do
      @tube.clear
    end

    it "should flush only buried jobs and return count" do
      2.times { |i| @tube.put "buried job #{i}" }
      2.times { @beanstalk.tubes.reserve.bury }
      @tube.put "ready job"

      count = @tube.flush_buried
      assert_equal 2, count
      assert_nil @tube.peek(:buried)
      refute_nil @tube.peek(:ready)
    end

    it "should return 0 when there are no buried jobs" do
      @tube.put "ready only"
      assert_equal 0, @tube.flush_buried
    end
  end # flush_buried
end # Tuber::Tube
