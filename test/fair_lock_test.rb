# frozen_string_literal: true

require File.expand_path('../test_helper', __FILE__)

describe Tuber::FairLock do
  before do
    @lock = Tuber::FairLock.new
  end

  it "should return what the block does, and say who has it" do
    assert_equal [:done, true], @lock.synchronize { [:done, @lock.owned?] }
    refute @lock.owned?
    @lock.synchronize { refute Thread.new { @lock.owned? }.value }
  end

  it "should let one thread in at a time" do
    inside = most = 0
    Array.new(8) do
      Thread.new do
        50.times do
          @lock.synchronize do
            most = [most, inside += 1].max
            Thread.pass
            inside -= 1
          end
        end
      end
    end.each(&:join)

    assert_equal [1, 0], [most, inside]
  end

  it "should give a waiting thread its turn when another keeps taking it" do
    done = false
    busy = Thread.new { @lock.synchronize { sleep 0.0001 } until done }
    sleep 0.05

    10.times { assert Thread.new { @lock.synchronize { :in } }.join(5), "the thread never got in" }
  ensure
    done = true
    busy.join
  end

  it "should be free after the block raises, or the thread that has it does" do
    assert_raises(KeyError) { @lock.synchronize { raise KeyError } }
    assert_raises(ThreadError) { @lock.synchronize { @lock.synchronize { flunk } } }

    assert Thread.new { @lock.synchronize { :in } }.join(5)
  end

  it "should be free after a thread is stopped, waiting for it or holding it" do
    200.times do
      threads = Array.new(3) { Thread.new { @lock.synchronize { Thread.pass } while true } }
      Thread.pass
      threads.each(&:kill).each(&:join)
    end

    assert Thread.new { @lock.synchronize { :in } }.join(5)
  end
end
