# frozen_string_literal: true

module Flipbook
  module GIF
    class Reader
      attr_reader :delays, :loop_setting

      def self.read(path, max_pixels: 16_384 * 16_384, max_frames: 10_000, max_total_pixels: 100_000_000)
        new(File.binread(path), max_pixels:, max_frames:, max_total_pixels:).read
      end

      def initialize(bytes, max_pixels: 16_384 * 16_384, max_frames: 10_000, max_total_pixels: 100_000_000)
        @bytes = String(bytes).b
        @offset = 0
        @max_pixels = Integer(max_pixels)
        @max_frames = Integer(max_frames)
        @max_total_pixels = Integer(max_total_pixels)
        raise ArgumentError, "limits must be positive" unless @max_pixels.positive? && @max_frames.positive? && @max_total_pixels.positive?
      end

      def read
        each_frame.to_a
      end

      # Yields each frame as soon as it is decoded and keeps none of them.
      def each_frame(&block)
        return enum_for(:each_frame) unless block

        read_blocks(&block)
      end

      def info
        read_blocks(decode: false) { nil }
        { width: @width, height: @height, frames: @delays.length, duration: @delays.sum, loop: @loop_setting }
      end

      private

      def read_blocks(decode: true)
        signature = take(6)
        raise Error, "invalid GIF signature" unless %w[GIF87a GIF89a].include?(signature)

        @width, @height, packed = take(7).unpack("v2C")
        raise Error, "invalid GIF dimensions" if @width.zero? || @height.zero? || @width * @height > @max_pixels

        @global_palette = read_palette(1 << ((packed & 7) + 1)) if (packed & 0x80).positive?
        @delays = []
        @decoded_pixels = 0
        @loop_setting = false
        # Browsers ignore the background color and use transparent instead.
        @canvas = Tessel::Image.new(@width, @height)
        @control = default_control
        @previous_disposal = nil
        @finished = false

        until @finished
          marker = byte
          case marker
          when 0x21 then read_extension
          when 0x2c then yield read_image(decode)
          when 0x3b then @finished = true
          else raise Error, "invalid GIF block marker 0x#{marker.to_s(16)}"
          end
        end
        raise Error, "GIF contains no frames" if @delays.empty?
      end

      def default_control
        { delay: 0, disposal: 0, transparent: nil }
      end

      def read_extension
        label = byte
        case label
        when 0xf9
          size = byte
          raise Error, "invalid GIF graphic control extension" unless size == 4

          packed, delay, transparent_index = take(4).unpack("C v C")
          raise Error, "invalid GIF graphic control terminator" unless byte.zero?
          disposal = (packed >> 2) & 7
          # Browsers read the undefined method 4 as 3, and the others as "keep the frame".
          disposal = { 4 => 3 }.fetch(disposal, 0) if disposal > 3

          @control = { delay: delay, disposal:, transparent: (packed & 1).positive? ? transparent_index : nil }
        when 0xff
          data = read_sub_blocks
          if data.start_with?("NETSCAPE2.0\x01") && data.bytesize >= 14
            count = data.unpack1("v", offset: 12)
            @loop_setting = count.zero? || count
          end
        when 0x01
          skip_sub_blocks # fixed plain-text header and text data are both sub-blocks
        else
          skip_sub_blocks
        end
      end

      def read_image(decode)
        left, top, width, height, packed = take(9).unpack("v4C")
        raise Error, "invalid GIF image dimensions" if width.zero? || height.zero?
        raise Error, "GIF frame limit exceeded" if @delays.length >= @max_frames
        # A frame can be larger than the canvas.
        @decoded_pixels += [width * height, @width * @height].max
        raise Error, "GIF total pixel limit exceeded; pass a larger max_total_pixels to read it" if @decoded_pixels > @max_total_pixels

        palette = (packed & 0x80).positive? ? read_palette(1 << ((packed & 7) + 1)) : @global_palette
        raise Error, "GIF frame has no color table" unless palette
        minimum_code_size = byte
        raise Error, "invalid GIF LZW code size" unless minimum_code_size.between?(1, 11)

        unless decode
          skip_sub_blocks
          return finish_frame
        end
        indices = LZW.decode(read_sub_blocks, minimum_code_size, width * height)
        indices = deinterlace(indices, width, height) if (packed & 0x40).positive?
        draw_frame(indices, palette, left, top, width, height)
      end

      def draw_frame(indices, palette, left, top, width, height)
        disposal = @control[:disposal]
        if @previous_disposal
          previous = @previous_disposal
          case previous[:method]
          when 2
            @canvas.fill_rect(*previous[:rect], [0, 0, 0, 0])
          when 3
            @canvas = previous[:restore]
          end
        end

        restore = @canvas.dup if disposal == 3
        transparent = @control[:transparent]
        largest = (indices.bytes.uniq - [transparent]).max
        raise Error, "GIF palette index is out of range" if largest && largest >= palette.length

        visible_width = (@width - left).clamp(0, width)
        visible_height = (@height - top).clamp(0, height)
        if visible_width < width || visible_height < height
          indices = indices.unpack("a#{width}" * visible_height).map { |row| row.byteslice(0, visible_width) }.join
          width, height = visible_width, visible_height
        end
        paint(indices, palette, transparent, left, top, width, height) if width.positive? && height.positive?
        @previous_disposal = { method: disposal, rect: [left, top, width, height], restore: }
        finish_frame
        @canvas.dup
      end

      def finish_frame
        @delays << Timing.decoded(@control[:delay], 100)
        @control = default_control
        nil
      end

      def paint(indices, palette, transparent, left, top, width, height)
        colors = palette.map { |red, green, blue| (red << 24) | (green << 16) | (blue << 8) | 255 }
        hole = transparent&.chr(Encoding::BINARY)
        unchanged = hole && hole * width
        canvas_rows = hole ? Diff.rows(@canvas.crop(left, top, width, height)) : []
        pixels = indices.unpack("a#{width}" * height).zip(canvas_rows).map do |row, before|
          next before if row == unchanged
          next row.bytes.map { |index| colors[index] }.pack("N*") unless hole && row.include?(hole)

          before.unpack("N*").zip(row.bytes).map { |pixel, index| index == transparent ? pixel : colors[index] }.pack("N*")
        end
        @canvas.blit(Tessel::Image.from_rgba(width, height, pixels.join), left, top, blend: :copy)
      end

      def deinterlace(indices, width, height)
        rows = Array.new(height)
        offset = 0
        [[0, 8], [4, 8], [2, 4], [1, 2]].each do |start, step|
          (start...height).step(step) do |y|
            rows[y] = indices.byteslice(offset, width)
            offset += width
          end
        end
        rows.join
      end

      def read_palette(count)
        take(count * 3).unpack("C*").each_slice(3).map(&:freeze)
      end

      def read_sub_blocks
        output = "".b
        loop do
          length = byte
          break if length.zero?

          output << take(length)
        end
        output
      end

      def skip_sub_blocks
        loop do
          length = byte
          break if length.zero?

          take(length)
        end
      end

      def take(length)
        raise Error, "truncated GIF data" if length.negative? || @offset + length > @bytes.bytesize

        result = @bytes.byteslice(@offset, length)
        @offset += length
        result
      end

      def byte
        take(1).getbyte(0)
      end
    end

    module LZW
      module_function

      def decode(bytes, minimum_code_size, expected_size)
        clear = 1 << minimum_code_size
        ending = clear + 1
        singles = Array.new([clear, 256].min) { |index| index.chr(Encoding::BINARY) }
        dictionary = singles.dup
        next_code = ending + 1
        width = minimum_code_size + 1
        limit = 1 << width
        words = bytes.ljust((bytes.bytesize + 3) / 4 * 4, "\0").unpack("V*")
        position = 0
        buffer = 0
        bits = 0
        previous = nil
        output = String.new(capacity: expected_size, encoding: Encoding::BINARY)

        loop do
          if bits < width
            word = words[position]
            raise Error, "truncated GIF LZW data" unless word

            buffer |= word << bits
            position += 1
            bits += 32
          end
          code = buffer & (limit - 1)
          buffer >>= width
          bits -= width
          if code == clear
            next_code = ending + 1
            width = minimum_code_size + 1
            limit = 1 << width
            previous = nil
            next
          end
          break if code == ending

          if code < next_code
            entry = dictionary[code] or raise Error, "invalid GIF LZW code"
          elsif code == next_code && previous
            entry = previous + singles[previous.getbyte(0)]
          else
            raise Error, "invalid GIF LZW code"
          end
          output << entry
          # Some programs write more pixels than the frame has.
          return output.byteslice(0, expected_size) if output.bytesize >= expected_size

          if previous && next_code < 4096
            dictionary[next_code] = previous + singles[entry.getbyte(0)]
            next_code += 1
            if next_code == limit && width < 12
              width += 1
              limit <<= 1
            end
          end
          previous = entry
        end
        raise Error, "truncated GIF LZW data"
      end
    end
  end
end
