# frozen_string_literal: true

module Flipbook
  # Editing methods return a new animation and leave the receiver alone.
  Animation = Struct.new(:frames, :delays, :loop, keyword_init: true) do
    def write(path, **options)
      Flipbook.write(path, frames, delay: delays, loop: self.loop, **options)
    end

    def duration
      delays.sum
    end

    def slice(range)
      raise TypeError, "frames must be a range such as 10..20" unless range.is_a?(Range)

      kept = frames[range]
      raise ArgumentError, "no frames in #{range} of #{frames.length}" if kept.nil? || kept.empty?

      self.class.new(frames: kept, delays: delays[range], loop: self.loop)
    end

    def reverse
      self.class.new(frames: frames.reverse, delays: delays.reverse, loop: self.loop)
    end

    # Browsers slow down frames shorter than 1/50 second, so a faster animation drops frames instead.
    def speed(factor)
      raise ArgumentError, "speed must be a positive number" unless factor.is_a?(Numeric) && factor.real? && factor.finite? && factor.positive?

      factor = Rational(factor.to_s)
      timed = frames.zip(delays.map { |delay| Rational(delay.to_s) / factor })
      timed = drop_short(timed) if factor > 1
      self.class.new(frames: timed.map(&:first), delays: timed.map(&:last), loop: self.loop)
    end

    # Keeps the aspect ratio when only one side is given.
    def resize(width: nil, height: nil)
      raise ArgumentError, "width or height is required" unless width || height

      source = frames.first
      width = width ? Integer(width) : [(source.width * Integer(height) / source.height.to_f).round, 1].max
      height = height ? Integer(height) : [(source.height * width / source.width.to_f).round, 1].max
      raise ArgumentError, "width and height must be positive" unless width.positive? && height.positive?

      hard_edges = frames.all? { |frame| (frame.bytes.unpack("x3C" * (frame.width * frame.height)).uniq - [0, 255]).empty? }
      scaler = Scaler.new(source.width, source.height, width, height, hard_edges:)
      self.class.new(frames: frames.map { |frame| scaler.scale(frame) }, delays: delays.dup, loop: self.loop)
    end

    private

    def drop_short(timed)
      kept = timed.each_with_object([]) do |(frame, delay), result|
        if result.any? && result.last[1] < Timing::SHORTEST
          result.last[1] += delay
        else
          result << [frame, delay]
        end
      end
      return kept unless kept.length > 1 && kept.last[1] < Timing::SHORTEST

      kept[-2][1] += kept.pop[1]
      kept
    end
  end
end
