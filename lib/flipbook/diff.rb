# frozen_string_literal: true

module Flipbook
  module Diff
    module_function

    # Returns the smallest changed rectangle, or nil when the images match.
    def bounds(previous, current)
      unless previous.is_a?(Tessel::Image) && current.is_a?(Tessel::Image)
        raise TypeError, "frames must be Tessel::Image values"
      end
      unless previous.width == current.width && previous.height == current.height
        raise ArgumentError, "frame dimensions must match"
      end

      before = previous.bytes
      after = current.bytes
      row_size = current.width * 4
      rows = (0...current.height).select do |y|
        before.byteslice(y * row_size, row_size) != after.byteslice(y * row_size, row_size)
      end
      return nil if rows.empty?

      left = current.width
      right = -1
      # Few rows change more on one side than the rows before them, so most of them need no look at single pixels.
      rows.each do |y|
        start = y * row_size
        if before.byteslice(start, left * 4) != after.byteslice(start, left * 4)
          old_row, new_row = [before, after].map { |bytes| bytes.byteslice(start, left * 4).unpack("N*") }
          left = old_row.each_index.find { |x| old_row[x] != new_row[x] }
        end
        start += (right + 1) * 4
        rest = row_size - ((right + 1) * 4)
        next if before.byteslice(start, rest) == after.byteslice(start, rest)

        old_row, new_row = [before, after].map { |bytes| bytes.byteslice(start, rest).unpack("N*") }
        last = old_row.length - 1
        last -= 1 while old_row[last] == new_row[last]
        right += last + 1
      end
      [left, rows.first, right - left + 1, rows.last - rows.first + 1]
    end

    # Most frames are opaque, which one comparison of all alphas shows. Most others repeat rows, and a row
    # without a zero byte has no transparent pixel.
    def transparent?(image)
      size = image.bytes.bytesize
      opaque = ((1 << (size * 8)) - 1) / 0xffff_ffff * 0xff
      return false if to_integer(image.bytes) & opaque == opaque

      alphas = "x3C" * image.width
      rows(image).uniq.any? { |row| row.include?("\0") && row.unpack(alphas).include?(0) }
    end

    # Crops the current frame and makes the pixels that did not change transparent.
    def changes(previous, current, rectangle)
      before, after = [previous, current].map { |image| to_integer(crop(image, rectangle).bytes) }
      size = rectangle[2] * rectangle[3] * 4
      pixels = ((1 << (size * 8)) - 1) / 0xffff_ffff
      different = before ^ after
      # The sum sets the highest bit of a pixel when any of its lower bits differs.
      lower = pixels * 0x7fff_ffff
      changed = ((((different & lower) + lower) | different) >> 31) & pixels
      Tessel::Image.from_rgba(rectangle[2], rectangle[3], to_bytes(after & (changed * 0xffff_ffff), size))
    end

    # Replaces the index of each pixel without any alpha. Returns nil when there is none.
    def mark_transparent(indices, image, index)
      alphas = image.bytes.unpack("N*").pack("C*")
      return unless alphas.include?("\0")

      padding = "\0" * (-indices.bytesize % 4)
      kept = to_integer(alphas.tr("\x01-\xFF".b, "\xFF".b) << padding)
      size = indices.bytesize + padding.bytesize
      cleared = ((1 << (size * 8)) - 1) ^ kept
      to_bytes((to_integer(indices + padding) & kept) | (cleared & to_integer(index.chr.b * size)), size).byteslice(0, indices.bytesize)
    end

    # Keeps the previous color of each pixel whose channels all changed by at most fuzz.
    # The result has to be the previous image of the next call, so that slow changes still add up.
    # Both images become integers with a 16-bit lane per channel, so a few operations compare every pixel.
    def settle(previous, current, fuzz)
      size = current.bytes.bytesize
      before, after = [previous, current].map { |image| to_integer(image.bytes) }
      pixels = ((1 << (size * 8)) - 1) / 0xffff_ffff
      channel = pixels * 0x00ff_00ff
      # In a lane, 0x400 stays set when a channel exceeds the other one by its limit. Alpha has to be equal.
      changed = [[8, 0x0001_0001 * (fuzz + 1)], [0, (0x0001_0000 * (fuzz + 1)) + 1]].map do |shift, limits|
        old = (before >> shift) & channel
        new = (after >> shift) & channel
        offset = pixels * (0x0400_0400 - limits)
        (new + offset - old) | (old + offset - new)
      end.reduce(:|)
      changed = ((changed >> 10) | (changed >> 26)) & pixels
      bytes = before ^ ((before ^ after) & (changed * 0xffff_ffff))
      Tessel::Image.from_rgba(current.width, current.height, to_bytes(bytes, size), metadata: current.metadata)
    end

    # Marshal stores an Integer as 16-bit parts from the lowest one, which is faster than hexadecimal digits.
    # The type "l" and the count of parts before the bytes let it load nothing but an Integer.
    def to_integer(bytes)
      Marshal.load("\x04\bl+\x04".b << [bytes.bytesize / 2].pack("V") << bytes.reverse)
    end

    # The added bit keeps leading zeros. Marshal stores integers of less than four bytes in another way.
    def to_bytes(integer, size)
      Marshal.dump(integer | (1 << (size * 8))).byteslice(-size - 2, size).reverse
    end

    def fuzz_value(value)
      return value if value.is_a?(Integer) && value.between?(0, 255)

      raise ArgumentError, "fuzz must be an integer from 0 to 255"
    end

    def rows(image)
      image.bytes.unpack("a#{image.width * 4}" * image.height)
    end

    def crop(image, rectangle)
      x, y, width, height = rectangle
      image.crop(x, y, width, height)
    end
  end
end
