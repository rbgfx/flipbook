# frozen_string_literal: true

module Flipbook
  # Editing methods return a new animation and leave the receiver alone.
  Animation = Struct.new(:frames, :delays, :loop, keyword_init: true) do
    def write(path, **options)
      Flipbook.write(path, frames, delay: delays, loop: self.loop, **options)
    end

    # The number of frames. A Struct would count its members.
    def length = frames.length
    alias_method :size, :length

    def duration
      delays.sum
    end

    def slice(range)
      raise TypeError, "frames must be a range such as 10..20" unless range.is_a?(Range)

      kept = frames[range]
      raise ArgumentError, "no frames in #{range} of #{frames.length}" if kept.nil? || kept.empty?

      self.class.new(frames: kept, delays: delays[range], loop: self.loop)
    end

    # Changes a copy of every frame. The block returns the new image, which may have another size.
    def map
      return to_enum(:map) { frames.length } unless block_given?

      images = frames.map { |frame| yield frame.dup }
      raise TypeError, "the block of map must return an image" unless images.all?(Tessel::Image)

      self.class.new(frames: images, delays: delays.dup, loop: self.loop)
    end

    def reverse
      self.class.new(frames: frames.reverse, delays: delays.reverse, loop: self.loop)
    end

    # Plays forwards and then backwards. The frames at both turns are shown once.
    def boomerang
      frames.length > 2 ? self + reverse.slice(1...-1) : slice(0..)
    end

    # Browsers slow down frames shorter than 1/50 second, so a faster animation drops frames instead.
    def speed(factor)
      raise ArgumentError, "speed must be a positive number" unless factor.is_a?(Numeric) && factor.real? && factor.finite? && factor.positive?

      factor = Rational(factor.to_s)
      timed = frames.zip(delays.map { |delay| Rational(delay.to_s) / factor })
      timed = drop_short(timed) if factor > 1
      self.class.new(frames: timed.map(&:first), delays: timed.map(&:last), loop: self.loop)
    end

    # Drops frames above a rate and plays as long as before. Each frame that stays is the one visible at a multiple of 1/rate.
    def max_fps(rate)
      raise ArgumentError, "the frame rate must be a positive number" unless rate.is_a?(Numeric) && rate.real? && rate.finite? && rate.positive?

      rate = Rational(rate.to_s)
      exact = delays.map { |delay| Rational(delay.to_s) }
      return slice(0..) if exact.all? { |delay| delay * rate >= 1 }

      time = 0
      shown = frames.zip(exact).each_with_object({}) do |(frame, delay), slots|
        slots[(time * rate).ceil / rate] = frame
        time += delay
      end
      shown.select! { |start, _frame| start < time }
      # The last frame stays on the screen when the animation ends.
      shown[shown.keys.last] = frames.last unless self.loop == true
      self.class.new(frames: shown.values, delays: [*shown.keys, time].each_cons(2).map { |start, finish| finish - start }, loop: self.loop)
    end

    # Shows the last frame longer, so that the end can be read before the animation starts again.
    def hold(seconds)
      raise ArgumentError, "hold must be a positive number of seconds" unless seconds.is_a?(Numeric) && seconds.real? && seconds.to_f.finite? && seconds.positive?

      self.class.new(frames: frames.dup, delays: [*delays[...-1], Rational(delays.last.to_s) + Rational(seconds.to_s)], loop: self.loop)
    end

    # Lets each frame turn into the next one within some seconds, which the animation then takes longer. The last frame
    # turns into the first one, unless the animation plays only once.
    def fade(seconds, fps: 20)
      raise ArgumentError, "fade must be a positive number of seconds" unless seconds.is_a?(Numeric) && seconds.real? && seconds.to_f.finite? && seconds.positive?
      raise ArgumentError, "the frame rate must be a positive number" unless fps.is_a?(Numeric) && fps.real? && fps.to_f.finite? && fps.positive?

      seconds = Rational(seconds.to_s)
      steps = [(seconds * Rational(fps.to_s)).round, 1].max
      following = self.loop ? frames.rotate(1) : frames[1..]
      parts = frames.zip(delays, following).map do |frame, delay, other|
        between = other && !other.equal?(frame) ? Array.new(steps) { |step| Mixer.between(frame, other, Rational(step + 1, steps + 1)) } : []
        [[frame, *between], [delay, *([seconds / steps] * between.length)]]
      end
      self.class.new(frames: parts.flat_map(&:first), delays: parts.flat_map(&:last), loop: self.loop)
    end

    # Plays the other animation after this one, which decides the loop setting.
    def +(other)
      raise TypeError, "only an animation can follow an animation" unless other.is_a?(Animation)

      sizes = [self, other].map { |animation| "#{animation.frames.first.width}x#{animation.frames.first.height}" }
      raise ArgumentError, "animations must have the same size, got #{sizes.join(" and ")}" unless sizes.uniq.one?

      self.class.new(frames: frames + other.frames, delays: delays + other.delays, loop: self.loop)
    end

    def crop(x, y, width, height)
      frame = frames.first
      inside = [x, y, width, height].all?(Integer) && x >= 0 && y >= 0 && width.positive? && height.positive? &&
               x + width <= frame.width && y + height <= frame.height
      raise ArgumentError, "the crop #{width}x#{height}+#{x}+#{y} must lie inside the #{frame.width}x#{frame.height} frame" unless inside

      self.class.new(frames: frames.map { |image| image.crop(x, y, width, height) }, delays: delays.dup, loop: self.loop)
    end

    # Keeps the aspect ratio when only one side is given.
    def resize(width: nil, height: nil)
      self.class.new(frames: Scaler.new(width:, height:).scale_all(frames), delays: delays.dup, loop: self.loop)
    end

    # All frames in one image, from left to right and from top to bottom. Places after the last frame stay transparent.
    def sheet(columns: frames.length)
      raise ArgumentError, "columns must be a positive integer" unless columns.is_a?(Integer) && columns.positive?

      width, height = frames.first.width, frames.first.height
      columns = [columns, frames.length].min
      frames.each_with_index.with_object(Tessel::Image.new(width * columns, height * frames.length.fdiv(columns).ceil)) do |(frame, index), image|
        row, column = index.divmod(columns)
        image.blit(frame, column * width, row * height, blend: :copy)
      end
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
