# frozen_string_literal: true

module Flipbook
  module GIF
    class Writer
      def self.open(path, **options, &block)
        Output.open(self, path, **options, &block)
      end

      def initialize(io, width:, height:, loop: true, palette: :per_frame, colors: 256, dither: :floyd_steinberg, transparent_index: nil, optimize: true, jobs: 1)
        @io = io
        @width = Integer(width)
        @height = Integer(height)
        raise ArgumentError, "GIF dimensions must be between 1 and 65535" unless @width.between?(1, 65_535) && @height.between?(1, 65_535)
        raise ArgumentError, "colors must be between 2 and 256" unless colors.is_a?(Integer) && colors.between?(2, 256)
        raise ArgumentError, "unknown dither: #{dither}" unless %i[none ordered floyd_steinberg].include?(dither)
        raise TypeError, "optimize must be true or false" unless [true, false].include?(optimize)
        raise ArgumentError, "jobs must be a positive integer" unless jobs.is_a?(Integer) && jobs.positive?

        @loop = loop_value(loop)
        @colors = colors
        @dither = dither
        @optimize = optimize
        @jobs = Process.respond_to?(:fork) ? jobs : 1
        @children = []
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
        transparent_pixels = Diff.transparent?(image)
        if @pending_frame
          disposal = (@pending_frame[:transparent] || transparent_pixels) ? 2 : 1
          write_pending(disposal)
          @canvas_cleared = disposal == 2
        end
        if @optimize && @previous_image && !transparent_pixels && !@canvas_cleared
          rectangle = Diff.bounds(@previous_image, image) || [0, 0, 1, 1]
          keeps_pixels = @palette_mode == :per_frame || @global_transparent_index
          frame = keeps_pixels ? Diff.changes(@previous_image, image, rectangle) : Diff.crop(image, rectangle)
        else
          rectangle = [0, 0, @width, @height]
          frame = image.dup
        end
        @pending_frame = { frame:, delay: frame_delay, rectangle:, transparent: transparent_pixels }
        @elapsed = elapsed
        @rounded_delay = target_delay
        @frame_count += 1
        @previous_image = image.dup
        self
      end

      def close
        return if @closed
        raise Error, "GIF contains no frames" if @frame_count.zero?

        write_pending(@pending_frame[:transparent] ? 2 : 1)
        write_oldest_child until @children.empty?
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
        if @jobs > 1
          write_oldest_child while @children.length >= @jobs
          @children << encode_in_child(@pending_frame, disposal)
        else
          write_frame(@pending_frame, disposal)
        end
        @pending_frame = nil
      end

      def encode_in_child(pending, disposal)
        reader, writer = IO.pipe(binmode: true)
        pid = Process.fork do
          reader.close
          # Without a reference, garbage collection here would flush the output of the parent a second time.
          @parent_io = @io
          @io = writer
          write_frame(pending, disposal)
          writer.close
          exit!(0)
        ensure
          exit!(1)
        end
        writer.close
        { reader:, process: Process.detach(pid), pending:, disposal: }
      end

      # A frame whose process failed is encoded here, which also raises its error.
      def write_oldest_child
        child = @children.shift
        bytes = child[:reader].read
        child[:reader].close
        child[:process].value&.success? ? @io << bytes : write_frame(child[:pending], child[:disposal])
      end

      def write_frame(pending, disposal)
        frame = pending[:frame]
        left, top, width, height = pending[:rectangle]
        palette, opaque_palette, transparent_index = frame_palette(frame, pending[:transparent])
        indices, = Tessel::Quantize.quantize(frame, palette: opaque_palette, dither: @dither)
        indices.each_byte.with_index { |index, offset| indices.setbyte(offset, index + 1) } if @palette_mode == :per_frame
        see_through = false
        if transparent_index
          frame.bytes.unpack("N*").each_with_index do |pixel, index|
            next unless pixel.nobits?(0xff)

            indices.setbyte(index, transparent_index)
            see_through = true
          end
        end
        transparent_index = nil unless see_through || disposal == 2

        write_control(pending[:delay], transparent_index, disposal:)
        write_image(left, top, width, height, indices, palette)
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
