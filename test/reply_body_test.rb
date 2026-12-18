# frozen_string_literal: true

# test/reply_body_test.rb

require File.expand_path('../test_helper', __FILE__)

# Bodies as servers send them, read without a server. The gem used to run
# these through a gsub and YAML.load, which turned every `-`, `:` and `~` in
# a value into `_` and let YAML guess the type of every bare value.
describe Tuber::ReplyBody do
  def parse(command, body)
    Tuber::ReplyBody.parse(command, body)
  end

  # The stats-job fields tuber puts after a RESERVED line's byte count once
  # the connection has sent `reserve-meta on`.
  describe "for the fields of a RESERVED line" do
    def fields(words)
      Tuber::ReplyBody.reserve_fields(words.split(' '))
    end

    it "reads the counts as numbers, and the tube and tags as text" do
      f = fields("tube=maintenance-x pri=100 delay=0 ttr=120 age=31 reserves=3 timeouts=0 " \
                 "disconnects=0 releases=2 buries=0 kicks=0 idempotency-key=12345 " \
                 "idempotency-ttl=300 group=2026-12-09 after-group=yes concurrency-key=true " \
                 "concurrency-limit=2 rate-key=007 rate-interval=500")

      assert_equal "maintenance-x", f['tube']
      assert_equal 100, f['pri']
      assert_equal 120, f['ttr']
      assert_equal 2, f['releases']
      assert_equal "12345", f['idempotency-key']
      assert_equal 300, f['idempotency-ttl']
      assert_equal "2026-12-09", f['group']
      assert_equal "yes", f['after-group']
      assert_equal "true", f['concurrency-key']
      assert_equal 2, f['concurrency-limit']
      assert_equal "007", f['rate-key']
      assert_equal 500, f['rate-interval']
    end

    it "keeps keys it doesn't know, in any order" do
      assert_equal({ "ready-time" => 1765300000, "tube" => "fetch" },
        fields("ready-time=1765300000 tube=fetch"))
    end

    it "splits each field at its first =" do
      assert_equal({ "tube" => "fetch", "future" => "a=b" }, fields("tube=fetch future=a=b"))
    end

    it "skips a word that isn't key=value" do
      assert_equal({ "tube" => "fetch" }, fields("stray tube=fetch =odd"))
    end

    it "is nil for a line without fields" do
      assert_nil fields("")
    end
  end

  describe "for list-jobs and list-reserved" do
    def jobs(command, body)
      Tuber::ReplyBody.jobs(Tuber::ReplyBody.parse(command, body))
    end

    it "reads each line as a job's id and stats" do
      first, second = jobs("list-jobs emails buried", <<~BODY)
        ---
        - 42 tube=emails pri=100 age=9120 buried-at=2026-12-15T14:03:11.482019553Z bury-reason=Net::ReadTimeout releases=2
        - 57 tube=123 pri=100 age=8800 buried-at=2026-12-15T14:05:40Z bury-reason=500 group=2026-12-09 new-field=x
      BODY

      assert_equal [42, "emails", 100, 2], [first.id, first.tube, first.pri, first.releases]
      assert_equal "Net::ReadTimeout", first.bury_reason
      assert_equal Time.utc(2026, 12, 15, 14, 3, 11 + Rational(482_019_553, 1_000_000_000)), first.buried_at
      assert_equal ["123", "500", "2026-12-09", "x"],
                   [second.tube, second.bury_reason, second.group, second.new_field]
      assert_nil second.concurrency_key
    end

    it "reads none as an empty list" do
      assert_equal [], jobs("list-jobs emails buried", "---\n")
      assert_equal [], jobs("list-reserved", "---\n")
    end
  end # list-jobs and list-reserved

  describe "for stats-job" do
    it "reads buried-at as a Time, and anything else there as it came" do
      { '"2026-12-15T14:03:11.5Z"' => Time.utc(2026, 12, 15, 14, 3, 11.5), '""' => nil, '"soon"' => "soon" }.each do |sent, read|
        read.nil? ? assert_nil(parse("stats-job 1", "---\nburied-at: #{sent}\n")["buried-at"]) :
                    assert_equal(read, parse("stats-job 1", "---\nburied-at: #{sent}\n")["buried-at"])
      end
    end

    it "reads groups as a list of names, whatever they look like" do
      { '"batch-1,2026-12-09,12345"' => %w[batch-1 2026-12-09 12345], '"12345"' => %w[12345], '""' => [] }.each do |sent, read|
        assert_equal read, parse("stats-job 1", "---\ngroups: #{sent}\n")["groups"]
      end
    end

    # tuber up to 0.17 sends the keys bare.
    before do
      @stats = parse("stats-job 42", <<~BODY)
        ---
        id: 42
        tube: "maintenance-x"
        state: reserved
        pri: 1024
        time-left: -1
        idempotency-key: book-4
        idempotency-ttl: 300
        group: 2026-12-09
        after-group: yes
        concurrency-key: 12345
        concurrency-limit: 2
      BODY
    end

    it "keeps - and : in values" do
      assert_equal "maintenance-x", @stats['tube']
      assert_equal "book-4", @stats['idempotency-key']
    end

    it "keeps keys that look like numbers, dates or booleans as sent" do
      assert_equal "12345", @stats['concurrency-key']
      assert_equal "2026-12-09", @stats['group']
      assert_equal "yes", @stats['after-group']
    end

    it "reads the job's id and counters as Integers" do
      assert_equal 42, @stats['id']
      assert_equal 1024, @stats['pri']
      assert_equal(-1, @stats['time-left'])
      assert_equal 2, @stats['concurrency-limit']
    end

    it "keeps other bare text as sent" do
      assert_equal "reserved", @stats['state']
    end

    it "keeps digits-only keys whole, leading zeros and all" do
      stats = parse("stats-job 1", "---\nidempotency-key: 0123\ngroup: 1_000\nafter-group: 0x1F\n")
      assert_equal "0123", stats['idempotency-key']
      assert_equal "1_000", stats['group']
      assert_equal "0x1F", stats['after-group']
    end

    it "reads a key that has none, empty or \"\", as nil" do
      stats = parse("stats-job 1", "---\nidempotency-key: \ngroup:\nconcurrency-key: \"\"\n")
      assert_nil stats['idempotency-key']
      assert_nil stats['group']
      assert_nil stats['concurrency-key']
      assert_equal %w[idempotency-key group concurrency-key], stats.keys
    end

    it "reads a quoted key, as servers that quote them send it" do
      stats = parse("stats-job 1", "---\nidempotency-key: \"12345\"\ngroup: \"book-4\"\n")
      assert_equal "12345", stats['idempotency-key']
      assert_equal "book-4", stats['group']
    end

    it "keeps the underscores StatStruct puts in key names out of the values" do
      struct = Tuber::StatStruct.from_hash(@stats)
      assert_equal "book-4", struct.idempotency_key
      assert_equal "maintenance-x", struct.tube
    end
  end

  describe "for stats" do
    it "reads tuber's stats" do
      stats = parse("stats", <<~BODY)
        ---
        current-jobs-ready: 3
        version: "tuber 0.17.0"
        rusage-utime: 0.012345
        rusage-stime: 1.500000
        binlog-enabled: true
        draining: false
        current-schedules-size: 0
        id: beb9a98625783835
        name:
        hostname: 38fe6a4f2833
        os: Linux 7.0.14-linuxkit
        platform: aarch64
      BODY

      assert_equal 3, stats['current-jobs-ready']
      assert_equal "tuber 0.17.0", stats['version']
      assert_equal 0.012345, stats['rusage-utime']
      assert_equal 1.5, stats['rusage-stime']
      assert_equal true, stats['binlog-enabled']
      assert_equal false, stats['draining']
      assert_equal 0, stats['current-schedules-size']
      assert_equal "beb9a98625783835", stats['id']
      assert_nil stats['name']
      assert_equal "38fe6a4f2833", stats['hostname']
      assert_equal "Linux 7.0.14-linuxkit", stats['os']
      assert_equal "aarch64", stats['platform']
    end

    it "keeps an instance id or name that is all digits as text" do
      stats = parse("stats", "---\nid: 0123456789012345\nname: 2026\nhostname: on\n")
      assert_equal "0123456789012345", stats['id']
      assert_equal "2026", stats['name']
      assert_equal "on", stats['hostname']
    end

    it "turns back the escapes in a quoted value" do
      stats = parse("stats", "---\nhostname: \"say \\\"hi\\\"\"\nos: \"C:\\\\tuber\"\n")
      assert_equal 'say "hi"', stats['hostname']
      assert_equal 'C:\\tuber', stats['os']
    end

    it "reads a quoted name as tuberq/tuber#9 sends it" do
      # A ? for each character that would need an escape: #9 sends none.
      assert_equal 'eu ?1? ? 2', parse("stats", "---\nname: \"eu ?1? ? 2\"\n")['name']
    end

    it "reads beanstalkd's stats" do
      stats = parse("stats", <<~BODY)
        ---
        current-jobs-urgent: 1
        max-job-size: 65535
        version: "1.13"
        rusage-utime: 0.000916
        binlog-max-size: 10485760
        draining: false
        id: 397c3510cea57aa9
        hostname: "nervous-energy.local"
        os: "Darwin Kernel Version 27.2.0: Thu Oct 15 00:02:46 PDT 2026; root:xnu-13432.41.4~25/RELEASE_ARM64_T6000"
        platform: "arm64"
      BODY

      assert_equal 1, stats['current-jobs-urgent']
      assert_equal "1.13", stats['version']
      assert_equal 0.000916, stats['rusage-utime']
      assert_equal false, stats['draining']
      assert_equal "397c3510cea57aa9", stats['id']
      assert_equal "nervous-energy.local", stats['hostname']
      assert_equal "Darwin Kernel Version 27.2.0: Thu Oct 15 00:02:46 PDT 2026; " \
                   "root:xnu-13432.41.4~25/RELEASE_ARM64_T6000", stats['os']
      assert_equal "arm64", stats['platform']
    end
  end

  describe "for stats-tube and stats-group" do
    it "keeps a tube or group named with digits as text" do
      assert_equal "123", parse("stats-tube 123", "---\nname: 123\npause: 0\n")['name']
      assert_equal "2026-12-09", parse("stats-group 2026-12-09", "---\nname: \"2026-12-09\"\nready: 1\n")['name']
    end

    it "reads tuber's six-place floats" do
      stats = parse("stats-tube t", "---\nname: \"t\"\nbury-rate: 0.250000\nprocessing-time-ewma: 12.000000\n")
      assert_equal 0.25, stats['bury-rate']
      assert_equal 12.0, stats['processing-time-ewma']
    end

    # tuber 0.25.0's histograms, which aren't scalars as all the rest are.
    it "reads a map of numbers as a Hash, its keys as they're sent" do
      stats = parse("stats-tube t", <<~BODY)
        ---
        name: "t"
        time-ready-samples: 40
        time-ready-within: {0.001: 2, 0.5: 9, 30: 38, 86400: 40}
        time-reserved-groups: {0.035: 0.689, 12: 0.311}
        time-reserved-recent: {0.024576: 0}
      BODY

      assert_equal({ 0.001 => 2, 0.5 => 9, 30 => 38, 86400 => 40 }, stats['time-ready-within'])
      assert_equal 38, stats['time-ready-within'][30]
      assert_equal 9, stats['time-ready-within'][0.5]
      assert_equal({ 0.035 => 0.689, 12 => 0.311 }, stats['time-reserved-groups'])
      assert_equal({ 0.024576 => 0 }, stats['time-reserved-recent'])
      assert_equal 40, stats['time-ready-samples']
    end

    it "keeps a map in the order it's sent" do
      stats = parse("stats-tube t", "---\ntime-ready-within: {0.001: 0, 1: 1, 0.5: 2}\n")
      assert_equal [0.001, 1, 0.5], stats['time-ready-within'].keys
    end

    it "reads a map with nothing in it as {}" do
      assert_equal({}, parse("stats-tube t", "---\ntime-reserved-groups: {}\n")['time-reserved-groups'])
    end

    it "keeps anything else in braces as text" do
      ["{", "{0.5}", "{ready: 1}", "{1: 2, 3}", "{1: {2: 3}}", "{1: 2} and on"].each do |text|
        assert_equal text, parse("stats-tube t", "---\nfuture: #{text}\n")['future']
      end
      assert_equal "{1: 2}", parse("stats-tube t", "---\nfuture: \"{1: 2}\"\n")['future']
    end

    # tuber 0.34.1's buried-jobs: the ids of the group's buried jobs, oldest
    # bury first.
    it "reads a list of numbers as an Array, in the order it's sent" do
      stats = parse("stats-group g", "---\nname: \"g\"\nburied: 2\nburied-jobs: [3, 1]\n")
      assert_equal [3, 1], stats['buried-jobs']
      assert_equal [42], parse("stats-group g", "---\nburied-jobs: [42]\n")['buried-jobs']
      assert_equal [0.5, 30], parse("stats-tube t", "---\nfuture: [0.5, 30]\n")['future']
    end

    it "reads a list with nothing in it as []" do
      assert_equal [], parse("stats-group g", "---\nburied-jobs: []\n")['buried-jobs']
    end

    it "keeps anything else in brackets as text" do
      ["[", "[a, b]", "[1,2]", "[1, ]", "[[1]]", "[1] and on"].each do |text|
        assert_equal text, parse("stats-group g", "---\nfuture: #{text}\n")['future']
      end
      assert_equal "[1, 2]", parse("stats-group g", "---\nfuture: \"[1, 2]\"\n")['future']
    end
  end

  describe "for stats-rate and list-rates" do
    it "keeps a key named with digits as text" do
      stats = parse("stats-rate 12345", "---\nkey: 12345\ninterval: 500\ninterval-left: 0\nready: 2\n")
      assert_equal({ "key" => "12345", "interval" => 500, "interval-left" => 0, "ready" => 2 }, stats)
      assert_equal %w[12345 shopify], parse("list-rates", "---\n- 12345\n- shopify\n")
    end
  end

  describe "for stats-idp and list-groups" do
    it "keeps a tube, key or group named with digits as text" do
      stats = parse("stats-idp 2026 12345", "---\ntube: \"2026\"\nkey: \"12345\"\nid: 7\nstate: deleted\ncooldown-left: 60\n")
      assert_equal({ "tube" => "2026", "key" => "12345", "id" => 7, "state" => "deleted", "cooldown-left" => 60 }, stats)
      assert_equal %w[12345 import], parse("list-groups", "---\n- 12345\n- import\n")
    end

    it "reads no groups as []" do
      assert_equal [], parse("list-groups", "---\n")
    end
  end

  describe "for stats-con and list-cons" do
    it "keeps a key named with digits as text" do
      stats = parse("stats-con 12345", "---\nkey: \"12345\"\nlimit: 4\nlimit-set: true\ninterval: 500\n")
      assert_equal "12345", stats['key']
      assert_equal 4, stats['limit']
      assert_equal true, stats['limit-set']
      assert_equal "2026-12-09", parse("stats-con 2026-12-09", "---\nkey: 2026-12-09\n")['key']
      assert_equal %w[12345 shopify], parse("list-cons", "---\n- 12345\n- shopify\n")
    end
  end

  describe "for key=value words" do
    it "reads numbers as numbers, skips a word without =, and is nil for none" do
      assert_equal({ "limit" => 4, "interval" => 500 }, Tuber::ReplyBody.words(%w[limit=4 bare interval=500]))
      assert_nil Tuber::ReplyBody.words([])
    end
  end

  describe "for list-tubes and list-tubes-watched" do
    it "reads every item as a String" do
      tubes = parse("list-tubes", "---\n- default\n- 123\n- yes\n- null\n- 0x1F\n- 1.5\n- maint-x\n")
      assert_equal %w[default 123 yes null 0x1F 1.5 maint-x], tubes
    end

    it "takes the quotes off a quoted item" do
      assert_equal %w[default 123], parse("list-tubes-watched", "---\n- \"default\"\n- \"123\"\n")
    end

    it "reads an empty list as []" do
      assert_equal [], parse("list-tubes", "---\n")
    end
  end
end
