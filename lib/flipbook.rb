# frozen_string_literal: true

require "tessel"

require_relative "flipbook/version"
require_relative "flipbook/timing"
require_relative "flipbook/output"
require_relative "flipbook/frame_queue"
require_relative "flipbook/gif/bit_writer"
require_relative "flipbook/gif/lzw"
require_relative "flipbook/gif/reader"
require_relative "flipbook/gif/writer"
require_relative "flipbook/apng/reader"
require_relative "flipbook/apng/writer"
require_relative "flipbook/diff"
require_relative "flipbook/scaler"
require_relative "flipbook/mixer"
require_relative "flipbook/animation"

module Flipbook
  class Error < StandardError; end

  module_function

  # Frames are encoded by up to `jobs` processes at a time.
  # The default palette is :global for an array and :per_frame for any other Enumerable, which is written frame by frame.
  def write(path, frames, fps: nil, delay: nil, loop: true, colors: 256, palette: nil, dither: :floyd_steinberg, optimize: true, jobs: 1, fuzz: 0)
    extension = File.extname(String(path)).downcase
    raise ArgumentError, "output path must end in .gif, .png, or .apng" unless %w[.gif .png .apng].include?(extension)

    if frames.is_a?(Enumerable) && !frames.is_a?(Array)
      options = extension == ".gif" ? { colors:, dither:, **stream_palette(palette) } : {}
      return write_stream(extension == ".gif" ? GIF::Writer : APNG::Writer, path, frames, fps:, delay:, loop:, optimize:, jobs:, fuzz:, **options)
    end
    frames = frames.map { |frame| image_of(frame) } if frames.is_a?(Array)
    raise TypeError, "frames must be an array or another Enumerable of Tessel::Image values; Flipbook.read_images reads files" unless frames.is_a?(Array) && frames.all? { |frame| frame.is_a?(Tessel::Image) }
    raise ArgumentError, "at least one frame is required" if frames.empty?
    raise ArgumentError, "frame dimensions must match" unless frames.all? { |frame| frame.width == frames.first.width && frame.height == frames.first.height }

    palette ||= :global
    delays = Timing.delays(frames.length, fps:, delay:, warn_short: extension == ".gif")
    if extension == ".gif"
      write_gif(path, frames, delays, loop:, colors:, palette:, dither:, optimize:, jobs:, fuzz:)
    else
      APNG::Writer.open(path, width: frames.first.width, height: frames.first.height, loop:, optimize:, jobs:, fuzz:) do |writer|
        frames.zip(delays).each do |frame, frame_delay|
          writer.add(frame, delay: frame_delay)
        end
      end
    end
  end

  def read(path, **options)
    read_animation(path, **options).frames
  end

  # Yields one frame at a time without keeping the others in memory.
  def each_frame(path, **options, &block)
    return enum_for(:each_frame, path, **options) unless block

    open_reader(path, options).each_frame(&block)
    nil
  end

  # Returns the size, number of frames, duration in seconds, and loop setting. It decodes no frames, so
  # that it takes little time and memory for long recordings too.
  def info(path, **options)
    open_reader(path, { max_total_pixels: 1 << 64, **options }).info
  end

  # With a width or height, each frame is resized as soon as it is read, and its full size is forgotten.
  def read_animation(path, width: nil, height: nil, **options)
    reader = open_reader(path, options)
    frames = width || height ? Scaler.new(width:, height:).scale_all(reader.each_frame) : reader.read
    Animation.new(frames:, delays: reader.delays, loop: reader.loop_setting)
  end

  def open_reader(path, options)
    bytes = File.binread(path)
    raise Error, "#{path}: not a GIF or APNG file" unless bytes.start_with?("GIF", Tessel::SIGNATURE)

    (bytes.start_with?(Tessel::SIGNATURE) ? APNG::Reader : GIF::Reader).new(bytes, **options)
  end
  private_class_method :open_reader

  # Makes an animation from still images, one frame per file. It resizes them like read_animation.
  # With the color `pad`, images of different sizes stand in the middle of frames of one size.
  def read_images(paths, fps: nil, delay: nil, width: nil, height: nil, pad: nil)
    raise TypeError, "paths must be an array" unless paths.is_a?(Array)
    raise ArgumentError, "at least one image is required" if paths.empty?

    delays = Timing.delays(paths.length, fps:, delay:, warn_short: false)
    return Animation.new(frames: read_padded(paths, width, height, pad), delays:, loop: true) if pad

    scaler = Scaler.new(width:, height:) if width || height
    first = nil
    images = paths.lazy.map do |path|
      image, size = read_still(path, scaler)
      first ||= size.tap { scaler&.source = size }
      raise ArgumentError, "images must have the same size unless they are padded: #{path} is #{size.join("x")}, but #{paths.first} is #{first.join("x")}" unless size == first

      image
    end
    frames = scaler ? scaler.scale_all(images) : images.to_a

    Animation.new(frames:, delays:, loop: true)
  end

  # The frames are as large as the first image after its own resizing. Larger images are made smaller to fit.
  def read_padded(paths, width, height, color)
    box = [width, height] if width && height
    paths.map do |path|
      if box
        scaler = Scaler.new(width: box[0], height: box[1], fit: true)
      elsif width || height
        scaler = Scaler.new(width:, height:)
      end
      image, size = read_still(path, scaler)
      scaler&.source = size
      image = scaler.scale_all([image]).first if scaler && !scaler.fits?(image)
      box ||= [image.width, image.height]
      Tessel::Image.new(*box, fill: color).blit(image, (box[0] - image.width) / 2, (box[1] - image.height) / 2)
    end
  end
  private_class_method :read_padded

  # Returns the image and the size of its file, both upright, because phones store many photos sideways.
  # A large JPEG file is read at a part of its size when the scaler makes it smaller anyway.
  def read_still(path, scaler)
    return Tessel.read(path).then { |image| [image, [image.width, image.height]] } unless Tessel::Image.method_defined?(:upright)

    size = Tessel.size(path) if scaler && Tessel.respond_to?(:size)
    image = size ? Tessel.read(path, min_size: scaler.min_size(size)) : Tessel.read(path)
    size ||= [image.width, image.height]
    [image.upright, image.orientation > 4 ? size.reverse : size]
  rescue Tessel::DecodeError, Tessel::UnsupportedError, Tessel::LimitError => e
    raise Error, "#{path}: #{e.message}"
  end
  private_class_method :read_still

  # Makes an animation from one image that holds the frames in a grid, from left to right and from top to bottom.
  def read_sheet(path, columns:, rows: 1, fps: nil, delay: nil)
    raise ArgumentError, "columns and rows must be positive integers" unless [columns, rows].all? { |count| count.is_a?(Integer) && count.positive? }

    delays = Timing.delays(columns * rows, fps:, delay:, warn_short: false)
    sheet = Tessel.read(path)
    unless (sheet.width % columns).zero? && (sheet.height % rows).zero?
      raise ArgumentError, "#{path} is #{sheet.width}x#{sheet.height}, which is not divisible into #{columns}x#{rows} frames"
    end

    width, height = sheet.width / columns, sheet.height / rows
    frames = Array.new(columns * rows) { |index| sheet.crop(index % columns * width, index / columns * height, width, height) }
    Animation.new(frames:, delays:, loop: true)
  rescue Tessel::DecodeError, Tessel::UnsupportedError, Tessel::LimitError => e
    raise Error, "#{path}: #{e.message}"
  end

  def write_gif(path, frames, delays, loop:, colors:, palette:, dither:, optimize:, jobs:, fuzz:)
    transparent = frames.any? { |frame| Diff.transparent?(frame) }
    global_palette = if palette == :per_frame
      :per_frame
    elsif palette == :global
      # Unchanged pixels of later frames use the transparent entry too.
      reserved = transparent || (optimize && frames.length > 1)
      opaque_count = if transparent
        [colors - 1, 1].max
      else
        reserved ? [colors, 255].min : colors
      end
      opaque = Tessel::Quantize.palette_for(frames, colors: [opaque_count, 2].max).first(opaque_count)
      reserved ? opaque + [[0, 0, 0]] : opaque
    elsif palette.is_a?(Array)
      raise ArgumentError, "palette needs one free entry for transparency" if transparent && palette.length >= 256

      reserved = transparent || (optimize && frames.length > 1 && palette.length < 256)
      reserved ? palette + [[0, 0, 0]] : palette
    else
      raise ArgumentError, "palette must be :global, :per_frame, or an RGB array"
    end
    transparent_index = global_palette.is_a?(Array) && reserved ? global_palette.length - 1 : nil

    GIF::Writer.open(path, width: frames.first.width, height: frames.first.height, loop:, palette: global_palette, colors:, dither:, transparent_index:, optimize:, jobs:, fuzz:) do |writer|
      frames.zip(delays).each { |frame, frame_delay| writer.add(frame, delay: frame_delay) }
    end
  end
  private_class_method :write_gif

  # Charts of Inkplot, sketches of Gesso, and others turn into images.
  def image_of(frame) = !frame.is_a?(Tessel::Image) && frame.respond_to?(:to_image) ? frame.to_image : frame
  private_class_method :image_of

  # Holds only the frames that the writer compares, so a long animation needs little memory.
  def write_stream(writer_class, path, frames, fps:, delay:, **options)
    delays = Timing.delays(delay.is_a?(Array) ? delay.length : 1, fps:, delay:, warn_short: false)
    writer = nil
    count = 0
    frames.each_entry do |frame|
      frame = image_of(frame)
      raise TypeError, "frames must be Tessel::Image values" unless frame.is_a?(Tessel::Image)

      writer ||= writer_class.open(path, width: frame.width, height: frame.height, **options)
      writer.add(frame, delay: delay.is_a?(Array) ? delays[count] || raise(ArgumentError, "delay count must match frame count") : delays.first)
      count += 1
    end
    raise ArgumentError, "at least one frame is required" unless writer
    raise ArgumentError, "delay count must match frame count" if delay.is_a?(Array) && delay.length != count

    writer.close
    writer = nil
    path
  ensure
    Output.discard(writer) if writer
  end
  private_class_method :write_stream

  def stream_palette(palette)
    return { palette: palette || :per_frame } if palette.nil? || palette == :per_frame
    raise ArgumentError, "a :global palette needs all frames; pass an array of frames, palette: :per_frame, or an RGB array" if palette == :global
    raise ArgumentError, "palette must be :global, :per_frame, or an RGB array" unless palette.is_a?(Array)
    return { palette: } if palette.length >= 256

    { palette: palette + [[0, 0, 0]], transparent_index: palette.length }
  end
  private_class_method :stream_palette
end
