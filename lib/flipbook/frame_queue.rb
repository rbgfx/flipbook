# frozen_string_literal: true

module Flipbook
  # Lets a writer encode up to `jobs` frames at a time, each in its own process, and write them in order.
  # The writer keeps its output in @io and encodes a frame in write_frame, which must not change the writer.
  module FrameQueue
    private

    def start_queue(jobs)
      raise ArgumentError, "jobs must be a positive integer" unless jobs.is_a?(Integer) && jobs.positive?

      @jobs = Process.respond_to?(:fork) ? jobs : 1
      @children = []
    end

    def enqueue_frame(*frame)
      return write_frame(*frame) if @jobs == 1

      write_oldest_child while @children.length >= @jobs
      @children << encode_in_child(frame)
    end

    def finish_queue
      write_oldest_child until @children.empty?
    end

    def encode_in_child(frame)
      reader, writer = IO.pipe(binmode: true)
      pid = Process.fork do
        reader.close
        # Without a reference, garbage collection here would flush the output of the parent a second time.
        @parent_io = @io
        @io = writer
        write_frame(*frame)
        writer.close
        exit!(0)
      ensure
        exit!(1)
      end
      writer.close
      { reader:, process: Process.detach(pid), frame: }
    end

    # A frame whose process failed is encoded here, which also raises its error.
    def write_oldest_child
      child = @children.shift
      bytes = child[:reader].read
      child[:reader].close
      child[:process].value&.success? ? @io << bytes : write_frame(*child[:frame])
    end
  end
  private_constant :FrameQueue
end
