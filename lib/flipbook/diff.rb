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
      rows.each do |y|
        old_row = before.byteslice(y * row_size, row_size).unpack("N*")
        new_row = after.byteslice(y * row_size, row_size).unpack("N*")
        first = 0
        first += 1 while first < left && old_row[first] == new_row[first]
        left = first
        last = current.width - 1
        last -= 1 while last > right && old_row[last] == new_row[last]
        right = last
      end
      [left, rows.first, right - left + 1, rows.last - rows.first + 1]
    end

    def transparent?(image)
      row_size = image.width * 4
      alphas = "x3C" * image.width
      bytes = image.bytes
      (0...image.height).any? { |y| bytes.unpack(alphas, offset: y * row_size).include?(0) }
    end

    # Crops the current frame and makes the pixels that did not change transparent.
    def changes(previous, current, rectangle)
      before = crop(previous, rectangle).bytes.unpack("N*")
      after = crop(current, rectangle).bytes.unpack("N*")
      pixels = after.each_with_index.map { |pixel, index| pixel == before[index] ? 0 : pixel }
      Tessel::Image.from_rgba(rectangle[2], rectangle[3], pixels.pack("N*"))
    end

    def crop(image, rectangle)
      x, y, width, height = rectangle
      image.crop(x, y, width, height)
    end
  end
end
