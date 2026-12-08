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
    # WAL + TOAST, plus the one-segment WAL reserve and per-body overhead
    # tuber's storage_limit_exceeded holds back before refusing a put.
    it "adds WAL, TOAST and tuber's reserve, against max-storage-bytes" do
      capacity = Tuber::Capacity.from_stats(persistent_stats)
      assert_equal 3 * MIB + 7 * MIB + 10 * MIB + 64, capacity.storage_used
      assert_equal 100 * MIB, capacity.storage_limit
      assert_in_delta 0.2, capacity.storage_fraction, 0.000001
    end

    it "reserves at least 64 KiB for a small WAL segment" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('binlog-max-size' => 4096))
      assert_equal 3 * MIB + 7 * MIB + 64 * 1024 + 64, capacity.storage_used
    end

    it "reserves nothing for the WAL once it has failed" do
      stats = persistent_stats('binlog-enabled' => false, 'binlog-failed' => true,
                               'binlog-max-size' => 0, 'binlog-total-bytes' => 0)
      capacity = Tuber::Capacity.from_stats(stats)
      assert_equal 7 * MIB + 64, capacity.storage_used
      assert_equal 100 * MIB, capacity.storage_limit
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

    it "reports max-storage-bytes 0 as unlimited" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-storage-bytes' => 0))
      assert capacity.storage_unlimited?
      assert_nil capacity.storage_fraction
    end
  end

  describe "for #fraction" do
    it "is the fuller budget" do
      capacity = Tuber::Capacity.from_stats(persistent_stats)
      assert_equal 0.25, capacity.fraction
      capacity = Tuber::Capacity.from_stats(persistent_stats('toast-total-bytes' => 67 * MIB))
      assert_in_delta 0.8, capacity.fraction, 0.000001
    end

    it "ignores an unlimited budget" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-storage-bytes' => 0))
      assert_equal 0.25, capacity.fraction
    end

    it "is nil when both budgets are unlimited" do
      capacity = Tuber::Capacity.from_stats(persistent_stats('max-jobs-size' => 0, 'max-storage-bytes' => 0))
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
  end
end
