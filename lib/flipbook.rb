# frozen_string_literal: true

require "tessel"

require_relative "flipbook/version"
require_relative "flipbook/timing"
require_relative "flipbook/output"
require_relative "flipbook/gif/bit_writer"
require_relative "flipbook/gif/lzw"
require_relative "flipbook/gif/reader"
require_relative "flipbook/gif/writer"
require_relative "flipbook/apng/reader"
require_relative "flipbook/apng/writer"
require_relative "flipbook/diff"

module Flipbook
  class Error < StandardError; end

  Animation = Struct.new(:frames, :delays, :loop, keyword_init: true)

  module_function

  def write(path, frames, fps: nil, delay: nil, loop: true, colors: 256, palette: :global, dither: :floyd_steinberg, optimize: true)
    raise TypeError, "frames must be an array of Tessel::Image values" unless frames.is_a?(Array) && frames.all? { |frame| frame.is_a?(Tessel::Image) }
    raise ArgumentError, "at least one frame is required" if frames.empty?
    raise ArgumentError, "frame dimensions must match" unless frames.all? { |frame| frame.width == frames.first.width && frame.height == frames.first.height }

    extension = File.extname(String(path)).downcase
    raise ArgumentError, "output path must end in .gif, .png, or .apng" unless %w[.gif .png .apng].include?(extension)

    delays = Timing.delays(frames.length, fps:, delay:, warn_short: extension == ".gif")
    if extension == ".gif"
      write_gif(path, frames, delays, loop:, colors:, palette:, dither:, optimize:)
    else
      APNG::Writer.open(path, width: frames.first.width, height: frames.first.height, loop:, optimize:) do |writer|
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

  def write_gif(path, frames, delays, loop:, colors:, palette:, dither:, optimize:)
    transparent = frames.any? { |frame| frame.bytes.unpack("N*").any? { |pixel| pixel.nobits?(0xff) } }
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

    GIF::Writer.open(path, width: frames.first.width, height: frames.first.height, loop:, palette: global_palette, colors:, dither:, transparent_index:, optimize:) do |writer|
      frames.zip(delays).each { |frame, frame_delay| writer.add(frame, delay: frame_delay) }
    end
  end
  private_class_method :write_gif

end
