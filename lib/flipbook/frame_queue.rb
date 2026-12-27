# frozen_string_literal: true

require "stringio"

module Flipbook
  # Lets a writer encode frames in up to `jobs` processes at a time, and write them in order.
  # To start a process takes longer than to encode a small frame, so small frames share one.
  # The writer keeps its output in @io and encodes a frame in write_frame, which must not change the writer.
  module FrameQueue
    BATCH_PIXELS = 1 << 18

    private

    def start_queue(jobs)
      raise ArgumentError, "jobs must be a positive integer" unless jobs.is_a?(Integer) && jobs.positive?

      @jobs = Process.respond_to?(:fork) ? jobs : 1
      @children = []
      @batch = []
      @batch_pixels = 0
    end

    def enqueue_frame(pixels, *frame)
      return write_frame(*frame) if @jobs == 1

      @batch << frame
      @batch_pixels += pixels
      return if @batch_pixels < BATCH_PIXELS

      write_oldest_child while @children.length >= @jobs
      @children << encode_in_child(@batch)
      @batch = []
      @batch_pixels = 0
    end

    def finish_queue
      write_oldest_child until @children.empty?
      @batch.each { |frame| write_frame(*frame) }
    end

    def encode_in_child(batch)
      reader, writer = IO.pipe(binmode: true)
      pid = Process.fork do
        reader.close
        # Without a reference, garbage collection here would flush the output of the parent a second time.
        @parent_io = @io
        # A full pipe would stop the process between two frames until the parent reads it.
        @io = StringIO.new("".b)
        batch.each { |frame| write_frame(*frame) }
        writer << @io.string
        writer.close
        exit!(0)
      ensure
        exit!(1)
      end
      writer.close
      { reader:, process: Process.detach(pid), batch: }
    end

    # The frames of a failed process are encoded here, which also raises their error.
    def write_oldest_child
      child = @children.shift
      bytes = child[:reader].read
      child[:reader].close
      return @io << bytes if child[:process].value&.success?

      child[:batch].each { |frame| write_frame(*frame) }
    end
  end
  private_constant :FrameQueue
end
