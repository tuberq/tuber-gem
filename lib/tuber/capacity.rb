# frozen_string_literal: true

class Tuber
  # How full a Tuber server is against its two put budgets, read from one
  # `stats` reply (see Tuber#capacity):
  #
  # * memory, `--max-jobs-size`: puts are refused with OUT_OF_MEMORY
  #   (Tuber::OutOfMemoryError) once it is spent;
  # * storage, `--max-storage-bytes`: puts are refused with OUT_OF_STORAGE
  #   (Tuber::OutOfStorageError) once it is spent. Only a persistent server
  #   (`-b`) enforces it.
  #
  # Each budget reads one of three ways:
  #
  # * known and limited: +*_used+ and +*_limit+ are Integers (bytes), and
  #   +*_fraction+ is used / limit;
  # * unlimited: +*_used+ is an Integer, +*_limit+ and +*_fraction+ are nil,
  #   and +*_unlimited?+ is true;
  # * unknown, because the server doesn't report the fields (beanstalkd, or a
  #   Tuber older than them): every field is nil and +*_known?+ is false.
  #
  # A fraction can pass 1.0, because the used figures include what tuber
  # holds back before refusing a put. At 1.0 every put is refused, except
  # that the storage budget still takes an empty body until it passes 1.0.
  #
  # @example Hold back background work once either budget is 80% spent
  #   capacity = tuber.capacity
  #   if capacity.fraction && capacity.fraction >= 0.8 # nil: unlimited or unknown
  #     # skip the background put
  #   end
  #
  class Capacity < Struct.new(:memory_used, :memory_limit, :storage_used, :storage_limit, keyword_init: true)
    # Disk tuber holds back for WAL churn: one WAL segment, but no less than
    # this (MIN_WAL_RESERVE in tuber's storage_limit_exceeded).
    MIN_WAL_RESERVE = 64 * 1024

    # Disk tuber allows for a body's record and segment headers on top of the
    # body itself (BODY_OVERHEAD in tuber's storage_limit_exceeded).
    BODY_OVERHEAD = 64

    # Reads the budgets from a `stats` reply body.
    #
    # Mirrors tuber's memory_in_use and storage_limit_exceeded (0.16 and
    # 0.17), as far as `stats` shows them. It misses schedule bytes staged by
    # a sync still in progress (memory) and, on tuber 0.16, the schedule
    # files on disk (storage). Tuber 0.17 keeps schedules in the WAL, which
    # binlog-total-bytes counts.
    #
    # @param [Hash{String => Object}] stats The parsed `stats` body
    # @return [Tuber::Capacity]
    # @api private
    def self.from_stats(stats)
      stats = {} unless stats.is_a?(Hash)
      new(**memory(stats), **storage(stats))
    end

    # @api private
    def self.memory(stats)
      used, limit = integers(stats, 'current-jobs-size', 'max-jobs-size')
      return {} unless used && limit
      # Schedules came after the budget; a Tuber without them holds none.
      schedules = stats.fetch('current-schedules-size', 0)
      return {} unless schedules.is_a?(Integer)
      { memory_used: used + schedules, memory_limit: limit.zero? ? nil : limit }
    end

    # @api private
    def self.storage(stats)
      limit, wal, toast, segment = integers(stats, 'max-storage-bytes', 'binlog-total-bytes',
                                            'toast-total-bytes', 'binlog-max-size')
      enabled = stats['binlog-enabled']
      return {} unless limit && wal && toast && segment && [true, false].include?(enabled)
      # binlog-enabled goes false both without -b and after a WAL failure;
      # only the first lifts the cap. A Tuber older than binlog-failed can't
      # tell them apart, so its failed WAL reads as unlimited; it refuses
      # every put with INTERNAL_ERROR then anyway.
      persistent = enabled || stats['binlog-failed'] == true
      return { storage_used: wal + toast, storage_limit: nil } unless persistent && limit.positive?
      reserve = enabled ? [segment, MIN_WAL_RESERVE].max : 0
      { storage_used: wal + toast + reserve + BODY_OVERHEAD, storage_limit: limit }
    end

    # @api private
    def self.integers(stats, *keys)
      keys.map { |key| stats[key].is_a?(Integer) ? stats[key] : nil }
    end

    private_class_method :memory, :storage, :integers

    # @return [Float, nil] memory_used / memory_limit; nil if unlimited or unknown
    def memory_fraction
      memory_limit && memory_used.fdiv(memory_limit)
    end

    # @return [Float, nil] storage_used / storage_limit; nil if unlimited or unknown
    def storage_fraction
      storage_limit && storage_used.fdiv(storage_limit)
    end

    # The fuller of the two budgets.
    #
    # @return [Float, nil] the larger fraction; nil if neither budget is both
    #   known and limited
    def fraction
      [memory_fraction, storage_fraction].compact.max
    end

    # @return [Boolean] the server reports the memory budget
    def memory_known?
      !memory_used.nil?
    end

    # @return [Boolean] the server reports the storage budget
    def storage_known?
      !storage_used.nil?
    end

    # @return [Boolean] the server reports at least one budget
    def known?
      memory_known? || storage_known?
    end

    # @return [Boolean] the memory budget is known and has no limit
    def memory_unlimited?
      memory_known? && memory_limit.nil?
    end

    # @return [Boolean] the storage budget is known and has no limit
    def storage_unlimited?
      storage_known? && storage_limit.nil?
    end
  end # Capacity
end # Tuber
