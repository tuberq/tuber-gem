# frozen_string_literal: true

# test/capacity_test.rb

require File.expand_path('../test_helper', __FILE__)

describe Tuber::Capacity do
  MIB = 1024 * 1024

  # The fields a persistent tuber 0.16 reports that capacity reads.
  def persistent_stats(overrides = {})
    {
      'version' => '0.16.0 (tuber)',
      'current-jobs-size' => 1 * MIB,
      'current-schedules-size' => 1 * MIB,
      'max-jobs-size' => 8 * MIB,
      'binlog-enabled' => true,
      'binlog-failed' => false,
      'binlog-max-size' => 10 * MIB,
      'binlog-total-bytes' => 3 * MIB,
      'toast-total-bytes' => 7 * MIB,
      'max-storage-bytes' => 100 * MIB,
    }.merge(overrides)
  end

  describe "for memory" do
    it "adds schedules to jobs, against max-jobs-size" do
      capacity = Tuber::Capacity.from_stats(persistent_stats)
      assert_equal 2 * MIB, capacity.memory_used
      assert_equal 8 * MIB, capacity.memory_limit
      assert_equal 0.25, capacity.memory_fraction
    end

    it "reports max-jobs-size 0 as unlimited" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-jobs-size' => 0))
      assert_equal 2 * MIB, capacity.memory_used
      assert_nil capacity.memory_limit
      assert_nil capacity.memory_fraction
      assert capacity.memory_known?
      assert capacity.memory_unlimited?
    end

    it "counts no schedules on a tuber that predates them" do
      stats = persistent_stats.reject { |k, _| k == 'current-schedules-size' }
      assert_equal 1 * MIB, Tuber::Capacity.from_stats(stats).memory_used
    end

    it "can pass 1.0 once puts are being refused" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('current-jobs-size' => 8 * MIB))
      assert_equal 1.125, capacity.memory_fraction
    end
  end

  describe "for storage" do
    # As tuber's storage_in_use: WAL + TOAST, against max-storage-bytes less
    # the one WAL segment it keeps back for the changes that free room.
    it "adds WAL and TOAST, against max-storage-bytes less a WAL segment" do
      capacity = Tuber::Capacity.from_stats(persistent_stats)
      assert_equal 3 * MIB + 7 * MIB, capacity.storage_used
      assert_equal 90 * MIB, capacity.storage_limit
      assert_in_delta 1 / 9.0, capacity.storage_fraction, 0.000001
    end

    it "is nothing used for an empty server" do
      stats = persistent_stats('binlog-total-bytes' => 0, 'toast-total-bytes' => 0)
      assert_equal 0.0, Tuber::Capacity.from_stats(stats).storage_fraction
    end

    it "keeps back at least 64 KiB for a small WAL segment" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('binlog-max-size' => 4096))
      assert_equal 100 * MIB - 64 * 1024, capacity.storage_limit
    end

    it "keeps nothing back for the WAL once it has failed" do
      stats = persistent_stats('binlog-enabled' => false, 'binlog-failed' => true,
                               'binlog-max-size' => 0, 'binlog-total-bytes' => 0)
      capacity = Tuber::Capacity.from_stats(stats)
      assert_equal 7 * MIB, capacity.storage_used
      assert_equal 100 * MIB, capacity.storage_limit
    end

    # -b requires a limit, so 0 is one, and tuber refuses every put.
    it "is full at max-storage-bytes 0" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-storage-bytes' => 0))
      assert_equal 0, capacity.storage_limit
      assert_equal 1.0, capacity.storage_fraction
      refute capacity.storage_unlimited?
    end

    it "is full with a limit no bigger than a WAL segment" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-storage-bytes' => 4 * MIB))
      assert_equal 0, capacity.storage_limit
      assert_equal 1.0, capacity.storage_fraction
    end

    it "reports an in-memory server as unlimited" do
      # tuber ignores --max-storage-bytes without -b but still reports it.
      stats = persistent_stats('binlog-enabled' => false, 'binlog-max-size' => 0,
                               'binlog-total-bytes' => 0, 'toast-total-bytes' => 0,
                               'max-storage-bytes' => 50 * MIB)
      capacity = Tuber::Capacity.from_stats(stats)
      assert_equal 0, capacity.storage_used
      assert_nil capacity.storage_limit
      assert_nil capacity.storage_fraction
      assert capacity.storage_unlimited?
    end

    it "reports an in-memory server without binlog-failed as unlimited" do
      stats = persistent_stats('binlog-enabled' => false, 'binlog-max-size' => 0,
                               'binlog-total-bytes' => 0, 'toast-total-bytes' => 0)
      stats.delete('binlog-failed')
      assert Tuber::Capacity.from_stats(stats).storage_unlimited?
    end

  end

  describe "for #fraction" do
    it "is the fuller budget" do
      capacity = Tuber::Capacity.from_stats(persistent_stats)
      assert_equal 0.25, capacity.fraction
      capacity = Tuber::Capacity.from_stats(persistent_stats('toast-total-bytes' => 69 * MIB))
      assert_in_delta 0.8, capacity.fraction, 0.000001
    end

    # Without -b, tuber ignores max-storage-bytes.
    def in_memory_stats(overrides = {})
      persistent_stats('binlog-enabled' => false, 'binlog-max-size' => 0,
                       'binlog-total-bytes' => 0, 'toast-total-bytes' => 0).merge(overrides)
    end

    it "ignores an unlimited budget" do
      capacity = Tuber::Capacity.from_stats(in_memory_stats)
      assert_equal 0.25, capacity.fraction
    end

    it "is nil when both budgets are unlimited" do
      capacity = Tuber::Capacity.from_stats(in_memory_stats('max-jobs-size' => 0))
      assert_nil capacity.fraction
      assert capacity.known?
    end
  end

  describe "for a server that doesn't report the budgets" do
    it "is unknown on beanstalkd" do
      stats = { 'version' => '1.13', 'current-jobs-ready' => 3, 'max-job-size' => 65535 }
      capacity = Tuber::Capacity.from_stats(stats)
      assert_nil capacity.memory_used
      assert_nil capacity.memory_limit
      assert_nil capacity.storage_used
      assert_nil capacity.storage_limit
      assert_nil capacity.fraction
      refute capacity.memory_known?
      refute capacity.storage_known?
      refute capacity.known?
      refute capacity.memory_unlimited?
      refute capacity.storage_unlimited?
    end

    it "keeps the budget it can read when the other is missing" do
      stats = persistent_stats.reject { |k, _| k == 'max-storage-bytes' }
      capacity = Tuber::Capacity.from_stats(stats)
      refute capacity.storage_known?
      assert_nil capacity.storage_used
      assert capacity.known?
      assert_equal 0.25, capacity.fraction
    end

    it "is unknown for a field that isn't a number" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('current-jobs-size' => 'lots'))
      refute capacity.memory_known?
    end

    it "is unknown for a body that isn't a hash" do
      refute Tuber::Capacity.from_stats(nil).known?
    end
  end

  describe "Tuber#capacity" do
    it "reads one stats reply" do
      connection = mock
      connection.expects(:transmit).with('stats').once.returns(:body => persistent_stats, :status => 'OK')
      client = Tuber.allocate
      client.instance_variable_set(:@connection, connection)
      assert_equal 0.25, client.capacity.memory_fraction
    end

    it "matches the server's own stats" do
      @beanstalk = Tuber.new(tuber_address)
      require_tuber!
      @beanstalk.tubes.find('gemtest.capacity').put('x' * 1000)
      stats = @beanstalk.connection.transmit('stats')[:body]
      capacity = @beanstalk.capacity
      assert capacity.memory_known?
      assert_equal stats['current-jobs-size'] + stats['current-schedules-size'].to_i, capacity.memory_used
      # A persistent server keeps bodies on disk, so a job's memory can be
      # well under its body size; it is never nothing.
      assert capacity.memory_used.positive?
      assert capacity.storage_known?
    end

    # From Tuber 0.28.0, /status on the metrics port has the same figures, as
    # percents to one place. Run with TUBER_TEST_STATUS_URL set to it, as
    # http://localhost:11301/status, to check that they agree.
    it "agrees with the server's /status" do
      url = ENV['TUBER_TEST_STATUS_URL']
      skip "set TUBER_TEST_STATUS_URL to check /status" unless url
      require 'net/http'
      require 'json'
      @beanstalk = Tuber.new(tuber_address)
      require_tuber!
      @beanstalk.tubes.find('gemtest.capacity').put('x' * 100_000)
      capacity = @beanstalk.capacity
      status = JSON.parse(Net::HTTP.get(URI(url)))
      { 'memory_percent' => capacity.memory_fraction,
        'storage_percent' => capacity.storage_fraction,
        'percent_full' => capacity.fraction }.each do |key, fraction|
        if fraction
          assert_in_delta status.fetch(key), fraction * 100, 0.05, key
        else
          refute status.key?(key), key
        end
      end
    end
  end
end
