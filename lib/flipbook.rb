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
    raise TypeError, "frames must be an array or another Enumerable of Tessel::Image values" unless frames.is_a?(Array) && frames.all? { |frame| frame.is_a?(Tessel::Image) }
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

  def read_animation(path, **options)
    bytes = File.binread(path)
    reader = (bytes.start_with?(Tessel::SIGNATURE) ? APNG::Reader : GIF::Reader).new(bytes, **options)
    Animation.new(frames: reader.read, delays: reader.delays, loop: reader.loop_setting)
  end

  # Makes an animation from still images, one frame per file.
  def read_images(paths, fps: nil, delay: nil)
    raise TypeError, "paths must be an array" unless paths.is_a?(Array)
    raise ArgumentError, "at least one image is required" if paths.empty?

    delays = Timing.delays(paths.length, fps:, delay:, warn_short: false)
    frames = paths.map do |path|
      Tessel.read(path)
    rescue Tessel::DecodeError, Tessel::UnsupportedError, Tessel::LimitError => e
      raise Error, "#{path}: #{e.message}"
    end
    sizes = frames.map { |frame| "#{frame.width}x#{frame.height}" }
    other = sizes.index { |size| size != sizes.first }
    raise ArgumentError, "images must have the same size: #{paths[other]} is #{sizes[other]}, but #{paths.first} is #{sizes.first}" if other

    Animation.new(frames:, delays:, loop: true)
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

  # Holds only the frames that the writer compares, so a long animation needs little memory.
  def write_stream(writer_class, path, frames, fps:, delay:, **options)
    delays = Timing.delays(delay.is_a?(Array) ? delay.length : 1, fps:, delay:, warn_short: false)
    writer = nil
    count = 0
    frames.each_entry do |frame|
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
