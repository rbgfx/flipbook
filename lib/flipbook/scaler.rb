# frozen_string_literal: true

module Flipbook
  # Scales frames by averaging the area that each new pixel covers.
  # Rows that repeat within a frame or in later ones are scaled once. Where only a part of a row
  # changed, only that part is scaled again, because little moves in most screen recordings.
  class Scaler
    # Keeps the aspect ratio when only one side is given. With `fit`, it also keeps the aspect ratio
    # inside both sides, and never enlarges.
    def initialize(width: nil, height: nil, fit: false)
      raise ArgumentError, "width or height is required" unless width || height

      @sides = [width && Integer(width), height && Integer(height)]
      raise ArgumentError, "width and height must be positive" unless @sides.compact.all?(&:positive?)

      @fit = fit
      @clear = @soft = false
      @narrowed = {}
      @earlier = {}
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
      row_size = @source_width * 4
      @rows.each_with_index do |(first, weights), y|
        block = bytes.byteslice(first * row_size, weights.length * row_size)
        before = @blocks[y]
        next if before == block

        @blocks[y] = block
        rows = split(block)
        changed = changed_columns(split(before), rows) if before
        @output[y] = if changed && changed.size <= @width / 2
          patch(@output[y], rows, weights, changed)
        else
          combine(rows.map { |row| narrow_once(row) }, weights)
        end
      end
      Tessel::Image.from_rgba(@width, @height, @output.join)
    end

    private

    def split(block)
      size = @source_width * 4
      Array.new(block.bytesize / size) { |index| block.byteslice(index * size, size) }
    end

    # Returns the target columns that show a pixel which differs between these rows.
    def changed_columns(before, after)
      ends = before.zip(after).filter_map do |old, new|
        next if old == new

        left = (0...old.bytesize).bsearch { |last| old.byteslice(0, last + 1) != new.byteslice(0, last + 1) }
        right = (1..old.bytesize).bsearch { |count| old.byteslice(-count, count) != new.byteslice(-count, count) }
        [left / 4, (old.bytesize - right) / 4]
      end
      first, last = ends.map(&:first).min, ends.map(&:last).max
      (first * @width / @source_width)..(((last + 1) * @width - 1) / @source_width)
    end

    def patch(line, rows, weights, changed)
      columns = @columns[changed]
      first = columns.first.first
      size = columns.last.first + columns.last.last.length - first
      part = combine(rows.map { |row| narrow(row.byteslice(first * 4, size * 4), columns) }, weights)
      line.byteslice(0, changed.first * 4) + part + line.byteslice((changed.last + 1) * 4..)
    end

    # Keeps about as many rows as two frames have.
    def narrow_once(row)
      if @narrowed.length > @source_height
        @earlier = @narrowed
        @narrowed = {}
      end
      @narrowed[row] ||= @earlier[row] || narrow(row, @columns)
    end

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
      return frames if @soft || !@clear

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
    def narrow(row, columns)
      pixels = row.unpack("N*")
      start = columns.first.first
      columns.each_with_object([]) do |(first, weights), sums|
        first -= start
        red = green = blue = alpha = 0
        index = 0
        while index < weights.length
          pixel = pixels[first + index]
          opacity = pixel & 255
          opacity.zero? ? @clear = true : @soft = true if opacity != 255
          share = opacity * weights[index]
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
      sums = Array.new(lines.first.length, 0)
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
