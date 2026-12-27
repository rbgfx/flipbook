# frozen_string_literal: true

module Flipbook
  # Scales frames by averaging the area that each new pixel covers.
  # Rows that repeat within a frame or in the next one are scaled once.
  class Scaler
    # Keeps the aspect ratio when only one side is given. With `fit`, it also keeps the aspect ratio
    # inside both sides, and never enlarges.
    def initialize(width: nil, height: nil, fit: false)
      raise ArgumentError, "width or height is required" unless width || height

      @sides = [width && Integer(width), height && Integer(height)]
      raise ArgumentError, "width and height must be positive" unless @sides.compact.all?(&:positive?)

      @fit = fit
      @alphas = []
      @narrowed = {}
      @blocks = []
      @output = []
    end

    # A photo of this size, stored upright or on its side, can be read this small. It stays at least
    # twice as large as its frame, so that averaging still smooths it.
    def min_size(size)
      [target(size), target(size.reverse).reverse].transpose.map { |sides| sides.max * 2 }
    end

    # Keeps the aspect ratio of the file when its image is read smaller.
    def source=(size)
      @width, @height = target(size)
    end

    def fits?(image) = [image.width, image.height] == [@width, @height]

    # Frames without soft alpha, such as those of a GIF, keep hard edges.
    def scale_all(frames)
      harden(frames.map { |frame| scale(frame) }.to_a)
    end

    def scale(image)
      measure(image) unless @source_width
      raise ArgumentError, "frame dimensions must match" unless image.width == @source_width && image.height == @source_height

      bytes = image.bytes
      @alphas |= bytes.unpack("x3C" * (@source_width * @source_height)).uniq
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

    def measure(image)
      @source_width = image.width
      @source_height = image.height
      self.source = [@source_width, @source_height] unless @width
      @columns = spans(@source_width, @width)
      @rows = spans(@source_height, @height)
    end

    def target((source_width, source_height))
      width, height = @sides
      if @fit
        scale = [width.fdiv(source_width), height.fdiv(source_height), 1].min
        return [source_width, source_height].map { |side| [(side * scale).round, 1].max }
      end
      [width || [(source_width * height / source_height.to_f).round, 1].max,
       height || [(source_height * width / source_width.to_f).round, 1].max]
    end

    # Runs after the last frame, because one frame with soft alpha keeps all of them soft.
    def harden(frames)
      return frames unless @alphas.include?(0) && (@alphas - [0, 255]).empty?

      frames.map do |frame|
        pixels = frame.bytes.unpack("N*").map! { |pixel| pixel & 255 < 128 ? 0 : pixel | 255 }
        Tessel::Image.from_rgba(@width, @height, pixels.pack("N*"))
      end
    end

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
        next 0 if alpha.zero?

        half = share / 2
        ((red + half) / share << 24) | ((green + half) / share << 16) | ((blue + half) / share << 8) | alpha
      end.pack("N*")
    end
  end
end
