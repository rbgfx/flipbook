# frozen_string_literal: true

module Flipbook
  module APNG
    class Reader
      Control = Struct.new(:width, :height, :left, :top, :delay, :disposal, :blend, :data, keyword_init: true)
      private_constant :Control

      attr_reader :delays, :loop_setting

      def self.read(path, **options)
        new(File.binread(path), **options).read
      end

      def initialize(bytes, max_pixels: 16_384 * 16_384, max_frames: 10_000, max_total_pixels: 100_000_000)
        @bytes = String(bytes).b
        @max_pixels = Integer(max_pixels)
        @max_frames = Integer(max_frames)
        @max_total_pixels = Integer(max_total_pixels)
        raise ArgumentError, "limits must be positive" unless @max_pixels.positive? && @max_frames.positive? && @max_total_pixels.positive?
      end

      def read
        each_frame.to_a
      end

      # Yields each frame as soon as it is decoded and keeps none of them.
      def each_frame
        return enum_for(:each_frame) unless block_given?

        controls = parse
        @delays = controls.map(&:delay)
        canvas = Tessel::Image.new(@width, @height)
        controls.each_with_index do |control, index|
          restore = canvas.dup if control.disposal == 2 && index.positive?
          blend = control.blend.zero? ? :copy : :alpha
          canvas.blit(decode_frame(control), control.left, control.top, blend:)
          frame = canvas.dup
          if restore
            canvas = restore
          elsif control.disposal.positive?
            canvas.fill_rect(control.left, control.top, control.width, control.height, [0, 0, 0, 0])
          end
          yield frame
        end
      end

      def info
        delays = parse.map(&:delay)
        { width: @width, height: @height, frames: delays.length, duration: delays.sum, loop: @loop_setting }
      end

      private

      def parse
        controls = []
        @color_chunks = []
        @frame_count = nil
        sequence = 0
        each_chunk do |type, data|
          case type
          when "IHDR" then read_header(data)
          when "PLTE", "tRNS" then @color_chunks << [type, data]
          when "acTL" then read_animation_control(data)
          when "fcTL"
            raise Error, "invalid APNG frame control" unless data.bytesize == 26

            sequence = check_sequence(data, sequence)
            controls << read_frame_control(data)
          when "IDAT"
            controls.last.data << data if controls.any?
          when "fdAT"
            raise Error, "invalid APNG frame data" unless data.bytesize >= 4 && controls.any?

            sequence = check_sequence(data, sequence)
            controls.last.data << data.byteslice(4..)
          end
        end
        raise Error, "PNG contains no animation" unless @frame_count
        raise Error, "APNG frame count does not match its control chunk" unless controls.length == @frame_count

        controls
      end

      def each_chunk
        raise Error, "invalid PNG signature" unless @bytes.start_with?(Tessel::SIGNATURE)

        offset = Tessel::SIGNATURE.bytesize
        type = nil
        until type == "IEND"
          length = @bytes.unpack1("N", offset:) if offset + 12 <= @bytes.bytesize
          raise Error, "truncated APNG data" unless length && offset + 12 + length <= @bytes.bytesize

          type = @bytes.byteslice(offset + 4, 4)
          data = @bytes.byteslice(offset + 8, length)
          raise Error, "APNG CRC mismatch" unless Zlib.crc32(data, Zlib.crc32(type)) == @bytes.unpack1("N", offset: offset + 8 + length)
          raise Error, "PNG is missing IHDR" if offset == Tessel::SIGNATURE.bytesize && type != "IHDR"

          yield type, data
          offset += length + 12
        end
      end

      def read_header(data)
        raise Error, "invalid PNG header" if data.bytesize != 13 || @header_tail

        @width, @height = data.unpack("N2")
        @header_tail = data.byteslice(8..)
        raise Error, "invalid APNG dimensions" if @width.zero? || @height.zero? || @width * @height > @max_pixels
      end

      def read_animation_control(data)
        raise Error, "invalid APNG animation control" unless data.bytesize == 8

        @frame_count, plays = data.unpack("N2")
        raise Error, "APNG contains no frames" if @frame_count.zero?
        raise Error, "APNG frame limit exceeded" if @frame_count > @max_frames
        raise Error, "APNG total pixel limit exceeded; pass a larger max_total_pixels to read it" if @frame_count * @width * @height > @max_total_pixels

        @loop_setting = { 0 => true, 1 => false }.fetch(plays, plays)
      end

      def read_frame_control(data)
        width, height, left, top, numerator, denominator, disposal, blend = data.unpack("x4N4n2C2")
        raise Error, "APNG frame rectangle is outside the canvas" if width.zero? || height.zero? || left + width > @width || top + height > @height
        raise Error, "unsupported APNG frame operation" if disposal > 2 || blend > 1

        delay = Timing.decoded(numerator, denominator.zero? ? 100 : denominator)
        Control.new(width:, height:, left:, top:, delay:, disposal:, blend:, data: "".b)
      end

      def check_sequence(data, expected)
        raise Error, "APNG chunks are out of order" unless data.unpack1("N") == expected

        expected + 1
      end

      def decode_frame(control)
        png = Tessel::SIGNATURE.dup
        Tessel::PNG::Chunk.write(png, "IHDR", [control.width, control.height].pack("N2") + @header_tail)
        @color_chunks.each { |type, data| Tessel::PNG::Chunk.write(png, type, data) }
        Tessel::PNG::Chunk.write(png, "IDAT", control.data)
        Tessel::PNG::Chunk.write(png, "IEND", "")
        Tessel.decode(png)
      rescue Tessel::DecodeError, Tessel::UnsupportedError, Tessel::LimitError => e
        raise Error, "invalid APNG frame: #{e.message}"
      end
    end
  end
end
