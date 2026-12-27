# frozen_string_literal: true

module Flipbook
  module GIF
    class Writer
      include FrameQueue

      def self.open(path, **options, &block)
        Output.open(self, path, **options, &block)
      end

      def initialize(io, width:, height:, loop: true, palette: :per_frame, colors: 256, dither: :floyd_steinberg, transparent_index: nil, optimize: true, jobs: 1, fuzz: 0)
        @io = io
        @width = Integer(width)
        @height = Integer(height)
        raise ArgumentError, "GIF dimensions must be between 1 and 65535" unless @width.between?(1, 65_535) && @height.between?(1, 65_535)
        raise ArgumentError, "colors must be between 2 and 256" unless colors.is_a?(Integer) && colors.between?(2, 256)
        raise ArgumentError, "unknown dither: #{dither}; use none, ordered, or floyd_steinberg" unless %i[none ordered floyd_steinberg].include?(dither)
        raise TypeError, "optimize must be true or false" unless [true, false].include?(optimize)
        start_queue(jobs)

        @loop = loop_value(loop)
        @colors = colors
        @dither = dither
        @optimize = optimize
        @fuzz = Diff.fuzz_value(fuzz)
        @previous_image = nil
        @elapsed = Rational(0)
        @rounded_delay = 0
        @closed = false
        @warned_short_delay = false
        @frame_count = 0
        @pending_frame = nil
        @canvas_cleared = false
        @palette_mode = palette
        if palette == :per_frame
          raise ArgumentError, "transparent_index is only valid with a global palette" unless transparent_index.nil?
          @global_palette = nil
          @global_transparent_index = 0
        else
          raise TypeError, "palette must be :per_frame or an RGB array" unless palette.is_a?(Array)
          @global_palette = validate_palette(palette)
          if transparent_index
            raise ArgumentError, "transparent_index must be the last palette entry" unless transparent_index == @global_palette.length - 1
            raise ArgumentError, "transparent_index is out of range" unless transparent_index.between?(0, @global_palette.length - 1)
            raise ArgumentError, "global palette must include opaque and transparent colors" if @global_palette.length < 2
          end
          @global_transparent_index = transparent_index
        end
        write_header
      end

      def add(image, delay:)
        raise IOError, "GIF writer is closed" if @closed
        raise TypeError, "frame must be a Tessel::Image" unless image.is_a?(Tessel::Image)
        raise ArgumentError, "frame dimensions must match the logical screen" unless image.width == @width && image.height == @height

        seconds = Timing.duration(delay)
        elapsed = @elapsed + seconds
        target_delay = (elapsed * 100).floor
        frame_delay = target_delay - @rounded_delay
        raise ArgumentError, "GIF frame delays cannot exceed 655.35 seconds" if frame_delay > 65_535
        if seconds < Timing::SHORTEST && !@warned_short_delay
          warn("Flipbook: delays below 1/50 second may be clamped by GIF viewers")
          @warned_short_delay = true
        end
        image = Diff.settle(@previous_image, image, @fuzz) if @fuzz.positive? && @previous_image
        image = image.dup
        transparent_pixels = Diff.transparent?(image)
        if @pending_frame
          disposal = (@pending_frame[:transparent] || transparent_pixels) ? 2 : 1
          write_pending(disposal)
          @canvas_cleared = disposal == 2
        end
        if @optimize && @previous_image && !transparent_pixels && !@canvas_cleared
          rectangle = Diff.bounds(@previous_image, image) || [0, 0, 1, 1]
          part = @palette_mode == :per_frame || @global_transparent_index ? [:changes, @previous_image, image, rectangle] : [:crop, image, rectangle]
        else
          rectangle = [0, 0, @width, @height]
          part = [:crop, image, rectangle]
        end
        # A large frame gets a process of its own, which can do this too. A small one must not keep its whole image.
        part = Diff.public_send(*part) if rectangle[2] * rectangle[3] < BATCH_PIXELS
        @pending_frame = { part:, delay: frame_delay, rectangle:, transparent: transparent_pixels }
        @elapsed = elapsed
        @rounded_delay = target_delay
        @frame_count += 1
        @previous_image = image
        self
      end

      def close
        return if @closed
        raise Error, "GIF contains no frames" if @frame_count.zero?

        write_pending(@pending_frame[:transparent] ? 2 : 1)
        finish_queue
        @io << ";".b
        @closed = true
        Output.finish(@io, @target_path, @target_mode) if @owns_io
        self
      end

      private

      def loop_value(value)
        return nil if value == false
        return 0 if value == true
        return value if value.is_a?(Integer) && value.between?(0, 65_535)

        raise ArgumentError, "loop must be true, false, or an integer from 0 to 65535"
      end

      def validate_palette(palette)
        raise ArgumentError, "palette must contain 1 to 256 colors" unless palette.length.between?(1, 256)
        palette.map do |color|
          unless color.is_a?(Array) && color.length == 3 && color.all? { |channel| channel.is_a?(Integer) && channel.between?(0, 255) }
            raise TypeError, "palette colors must be RGB triples"
          end
          color.dup
        end
      end

      def frame_palette(image, transparent_pixels)
        if @global_palette
          opaque = @global_transparent_index ? @global_palette[0...-1] : @global_palette
          raise ArgumentError, "transparent pixels need a transparent palette entry" if transparent_pixels && !@global_transparent_index
          return [@global_palette, opaque, @global_transparent_index]
        end

        opaque_count = [@colors - 1, 1].max
        opaque = Tessel::Quantize.palette_for(image, colors: [opaque_count, 2].max).first(opaque_count)
        [[[0, 0, 0]] + opaque, opaque, 0]
      end

      def write_pending(disposal)
        enqueue_frame(@pending_frame[:rectangle].last(2).reduce(:*), @pending_frame, disposal)
        @pending_frame = nil
      end

      def write_frame(pending, disposal)
        frame = pending[:part].is_a?(Array) ? Diff.public_send(*pending[:part]) : pending[:part]
        left, top, width, height = pending[:rectangle]
        palette, opaque_palette, transparent_index = frame_palette(frame, pending[:transparent])
        indices, = Tessel::Quantize.quantize(frame, palette: opaque_palette, dither: @dither)
        indices = indices.tr("\x00-\xFE".b, "\x01-\xFF".b) if @palette_mode == :per_frame
        marked = Diff.mark_transparent(indices, frame, transparent_index) if transparent_index
        transparent_index = nil unless marked || disposal == 2

        write_control(pending[:delay], transparent_index, disposal:)
        write_image(left, top, width, height, marked || indices, palette)
      end

      def write_header
        @io << "GIF89a".b << [@width, @height].pack("v2")
        if @global_palette
          bits, size = table_size(@global_palette.length)
          @io << [0x80 | 0x70 | (bits - 1), @global_transparent_index || 0, 0].pack("C3")
          write_palette(@global_palette, size)
        else
          @io << [0x80 | 0x70, 0, 0].pack("C3")
          write_palette([[0, 0, 0]], 2)
        end
        if @loop
          @io << "!\xFF\x0BNETSCAPE2.0\x03\x01".b << [@loop].pack("v") << "\0".b
        end
      end

      def write_control(delay, transparent_index, disposal:)
        packed = disposal << 2
        packed |= 0x01 if transparent_index
        @io << "!\xF9\x04".b << [packed, delay, transparent_index || 0, 0].pack("CvCC")
      end

      def write_image(left, top, width, height, indices, palette)
        local = !@global_palette
        bits, size = table_size(palette.length)
        descriptor_flags = local ? 0x80 | (bits - 1) : 0
        @io << ",".b << [left, top, width, height, descriptor_flags].pack("v4C")
        write_palette(palette, size) if local
        minimum = [bits, 2].max
        @io << minimum.chr(Encoding::BINARY) << LZW.encode(indices, minimum)
      end

      def table_size(count)
        bits = [[(count - 1).bit_length, 1].max, 8].min
        [bits, 1 << bits]
      end

      def write_palette(palette, size)
        palette.each { |rgb| @io << rgb.pack("C3") }
        (size - palette.length).times { @io << "\0\0\0".b }
      end

    end
  end
end
