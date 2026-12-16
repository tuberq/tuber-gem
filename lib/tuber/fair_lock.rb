# frozen_string_literal: true

class Tuber
  # A Mutex that a thread can't keep to itself by taking it over and over.
  #
  # Ruby's wakes a waiting thread when it's unlocked, but doesn't hold the lock
  # for it: the thread that unlocked it goes on running, and has it back before
  # the other starts. One thread putting jobs in a loop kept every other thread
  # off a client they shared until it was done, however long that took, unless
  # it stopped for something else in between.
  #
  # Here a thread waits for the lock holding a second one, its place at the
  # head of the queue. The thread that had the lock needs that place before it
  # can have the lock again, so it waits its turn.
  #
  # @api private
  class FairLock
    def initialize
      @place = Mutex.new
      @lock = Mutex.new
    end

    # Runs the block with the lock held.
    #
    # An exception raised in the thread from outside, as Timeout's is, can come
    # at any point in here, so the lock itself is only held by
    # Mutex#synchronize, which always lets go.
    #
    # @return What the block returns
    # @raise [ThreadError] The thread has the lock already
    def synchronize
      @place.lock
      @lock.synchronize do
        @place.unlock
        yield
      end
    ensure
      @place.unlock if @place.owned?
    end

    # @return [Boolean] Whether the current thread has the lock
    def owned?
      @lock.owned?
    end
  end
end
