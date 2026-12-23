# frozen_string_literal: true

module Flipbook
  # Scales frames by averaging the area that each new pixel covers.
  # Rows that repeat within a frame or in the next one are scaled once.
  class Scaler
    def initialize(source_width, source_height, width, height, hard_edges:)
      @source_width = source_width
      @source_height = source_height
      @width = width
      @height = height
      @hard_edges = hard_edges
      @columns = spans(source_width, width)
      @rows = spans(source_height, height)
      @narrowed = {}
      @blocks = []
      @output = []
    end

    def scale(image)
      raise ArgumentError, "frame dimensions must match" unless image.width == @source_width && image.height == @source_height

      bytes = image.bytes
      row_size = @source_width * 4
      previous = @narrowed
      @narrowed = {}
      @rows.each_with_index do |(first, weights), y|
        block = bytes.byteslice(first * row_size, weights.length * row_size)
        lines = weights.each_index.map do |index|
          row = block.byteslice(index * row_size, row_size)
          @narrowed[row] ||= previous[row] || narrow(row)
        end
        next if @blocks[y] == block

        @blocks[y] = block
        @output[y] = combine(lines, weights)
      end
      Tessel::Image.from_rgba(@width, @height, @output.join)
    end

    private

    # Lists the first source index and the share of each source pixel for every target pixel.
    def spans(source, target)
      Array.new(target) do |index|
        start = index * source
        stop = start + source
        first = start / target
        [first, (first..(stop - 1) / target).map { |position| [stop, (position + 1) * target].min - [start, position * target].max }]
      end
    end

    # Sums the colors, weighted by alpha, and the alpha of each target column.
    def narrow(row)
      pixels = row.unpack("N*")
      @columns.each_with_object([]) do |(first, weights), sums|
        red = green = blue = alpha = 0
        index = 0
        while index < weights.length
          pixel = pixels[first + index]
          share = (pixel & 255) * weights[index]
          red += (pixel >> 24) * share
          green += ((pixel >> 16) & 255) * share
          blue += ((pixel >> 8) & 255) * share
          alpha += share
          index += 1
        end
        sums << red << green << blue << alpha
      end
    end

    def combine(lines, weights)
      total = @source_width * @source_height
      sums = Array.new(@width * 4, 0)
      lines.each_with_index do |line, index|
        weight = weights[index]
        position = 0
        while position < sums.length
          sums[position] += line[position] * weight
          position += 1
        end
      end
      sums.each_slice(4).map do |red, green, blue, share|
        alpha = (share + (total / 2)) / total
        alpha = alpha < 128 ? 0 : 255 if @hard_edges
        next 0 if alpha.zero?

        half = share / 2
        ((red + half) / share << 24) | ((green + half) / share << 16) | ((blue + half) / share << 8) | alpha
      end.pack("N*")
    end
  end
end
