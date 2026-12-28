# frozen_string_literal: true

require "open3"
require "rbconfig"
require "test/unit"
require "tmpdir"
require "flipbook"

class FlipbookTest < Test::Unit::TestCase
  def test_gif_lzw_round_trips_code_width_growth_and_dictionary_reset
    bytes = Random.new(1).bytes(20_000)

    encoded = Flipbook::GIF::LZW.encode(bytes, 8)
    assert_equal 255, encoded.getbyte(0)
    assert_equal bytes, Flipbook::GIF::LZW.decode(unwrap_sub_blocks(encoded), 8, bytes.bytesize)
    assert_equal bytes, decode_lzw(unwrap_sub_blocks(encoded), 8, expected_size: bytes.bytesize)
  end

  def test_gif_lzw_starts_with_a_clear_code_and_ends_at_any_width
    random = Random.new(2)
    (2..8).each do |size|
      [*0..40, 252, 253, 254, 255, 509, 510, 511].each do |length|
        bytes = Array.new(length) { random.rand(1 << size) }.pack("C*")
        encoded = unwrap_sub_blocks(Flipbook::GIF::LZW.encode(bytes, size))
        assert_equal 1 << size, read_lzw_code(encoded, 0, size + 1)
        assert_equal bytes, decode_lzw(encoded, size, expected_size: length), "#{size} bits, #{length} indices"
      end
    end
    [1, 9].each { |size| assert_raise(ArgumentError) { Flipbook::GIF::LZW.encode("\0", size) } }
  end

  def test_gif_lzw_repeats_patterns_across_dictionaries
    random = Random.new(3)
    bytes = Array.new(1200) { random.bytes(random.rand(1..3)) * random.rand(1..800) }.join
    encoded = Flipbook::GIF::LZW.encode(bytes, 8)
    assert_operator encoded.bytesize * 8, :<, bytes.bytesize
    assert_equal bytes, Flipbook::GIF::LZW.decode(unwrap_sub_blocks(encoded), 8, bytes.bytesize)
  end

  def test_info_tells_the_same_as_the_decoded_animation
    images = Array.new(4) { |index| Tessel::Image.new(6, 5, fill: "#336699").fill_rect(index, 1, 2, 3, [index * 60, 0, 0, index.odd? ? 255 : 0]) }
    Dir.mktmpdir do |directory|
      [["a.gif", { palette: :per_frame, loop: 3 }], ["b.gif", { palette: :global, loop: false }], ["c.apng", { loop: true }]].each do |name, options|
        path = File.join(directory, name)
        Flipbook.write(path, images, delay: [0.1, 0.25, 0.1, 1], **options)
        animation = Flipbook.read_animation(path)
        assert_equal({ width: 6, height: 5, frames: 4, duration: animation.duration, loop: animation.loop }, Flipbook.info(path))
        assert_raise(Flipbook::Error) { Flipbook.info(path, max_total_pixels: 119) }
        File.binwrite(path, File.binread(path)[0..-9])
        assert_raise(Flipbook::Error) { Flipbook.info(path) }
      end
    end
  end

  def test_gif_write_uses_cumulative_centisecond_rounding
    images = [solid([255, 0, 0, 255]), solid([255, 0, 0, 255]), solid([255, 0, 0, 255])]
    images[1][1, 0] = [0, 0, 255, 255]
    images[2][1, 0] = [0, 255, 0, 255]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "test.gif")
      Flipbook.write(path, images, fps: 30)
      bytes = File.binread(path)

      assert bytes.start_with?("GIF89a")
      assert bytes.end_with?(";".b)
      delays = bytes.scan(/!\xF9\x04(.{4})\x00/mn).map { |data| data.first.byteslice(1, 2).unpack1("v") }
      assert_equal [3, 3, 4], delays
      assert_equal 3, bytes.scan(/!\xF9\x04/n).length
      assert_equal images.map(&:bytes), Flipbook.read(path).map(&:bytes)
    end
  end

  def test_write_takes_objects_with_to_image
    images = %w[#ff0000 #0000ff].map { |color| Tessel::Image.new(4, 4, fill: color) }
    charts = images.map { |image| Struct.new(:to_image).new(image) }
    Dir.mktmpdir do |directory|
      %w[a.gif a.apng].each do |name|
        paths = %w[images charts stream].map { |kind| File.join(directory, "#{kind}-#{name}") }
        Flipbook.write(paths[0], images, fps: 2)
        Flipbook.write(paths[1], charts, fps: 2)
        Flipbook.write(paths[2], charts.each, fps: 2)
        assert_equal File.binread(paths[0]), File.binread(paths[1])
        assert_equal images.map(&:bytes), Flipbook.read(paths[2]).map(&:bytes)
      end
    end
  end

  def test_write_takes_frames_one_at_a_time_from_an_enumerator
    frame = ->(index) { Tessel::Image.new(20, 10, fill: "#204060").fill_rect(index, 2, 3, 3, [255, index, 0, 255]) }
    images = Array.new(40, &frame)
    alive = []
    generated = Enumerator.new do |frames|
      40.times do |index|
        frames << frame.call(index)
        GC.start if (index % 10).zero?
        alive << ObjectSpace.each_object(Tessel::Image).count if (index % 10).zero?
      end
    end

    Dir.mktmpdir do |directory|
      %w[gif apng].each do |extension|
        path = File.join(directory, "stream.#{extension}")
        alive.clear
        assert_equal path, Flipbook.write(path, generated, fps: 25)
        assert_operator alive.max - images.length, :<, 25
        assert_equal images.map(&:bytes), Flipbook.read(path).map(&:bytes)

        delays = [Rational(1, 10), Rational(1, 5), Rational(3, 10)]
        Flipbook.write(path, images.lazy.first(3).each_entry, delay: delays, loop: 2)
        assert_equal [delays, 2], Flipbook.read_animation(path).then { |animation| [animation.delays, animation.loop] }
      end
    end
  end

  def test_jobs_write_the_same_gif
    random = Random.new(1)
    frames = Array.new(5) { |index| Tessel::Image.from_rgba(20, 12, Array.new(240) { [random.rand(256), index * 40, random.rand(256), 255] }.flatten.pack("C*")) }
    frames[3][4, 4] = [0, 0, 0, 0]
    colors = [[0, 0, 0], [255, 0, 0], [90, 90, 200]]
    Dir.mktmpdir do |directory|
      alone, shared = %w[alone.gif shared.gif].map { |name| File.join(directory, name) }
      [[frames, :global], [frames, :per_frame], [frames, colors], [frames.each, nil]].each do |source, palette|
        Flipbook.write(alone, source, delay: [0.1, 0.2, 0.3, 0.4, 0.5], palette:)
        Flipbook.write(shared, source, delay: [0.1, 0.2, 0.3, 0.4, 0.5], palette:, jobs: 2)
        assert_equal File.binread(alone), File.binread(shared)
      end
      assert_equal 5, Flipbook.read(shared).length
      [0, -1, 1.5, nil].each { |jobs| assert_raise(ArgumentError) { Flipbook.write(shared, frames, fps: 10, jobs:) } }
    end
  end

  def test_jobs_write_the_same_apng
    random = Random.new(1)
    frames = Array.new(5) { |index| Tessel::Image.from_rgba(20, 12, Array.new(240) { [random.rand(256), index * 40, 9, 255] }.flatten.pack("C*")) }
    frames[3][4, 4] = [0, 0, 0, 0]
    frames << frames.last.dup
    Dir.mktmpdir do |directory|
      alone, shared = %w[alone.png shared.png].map { |name| File.join(directory, name) }
      [[frames, true], [frames.each, true], [frames, false]].each do |source, optimize|
        Flipbook.write(alone, source, fps: 10, optimize:)
        Flipbook.write(shared, source, fps: 10, optimize:, jobs: 2)
        assert_equal File.binread(alone), File.binread(shared)
      end
      assert_equal frames.map(&:bytes), Flipbook.read(shared).map(&:bytes)
      # A socket or pipe cannot seek, so the writer collects the frames first.
      reader, pipe = IO.pipe(binmode: true)
      writer = Flipbook::APNG::Writer.new(pipe, width: 20, height: 12, optimize: false, jobs: 2, buffered: true)
      frames.each { |frame| writer.add(frame, delay: Rational(1, 10)) }
      received = Thread.new { reader.read }
      writer.close
      pipe.close
      assert_equal File.binread(alone), received.value
      assert_raise(ArgumentError) { Flipbook.write(shared, frames, fps: 10, jobs: 0) }
      assert_raise(ArgumentError) { Flipbook.write(shared, frames, delay: 70_000, jobs: 2) }
    end
  end

  def test_jobs_share_large_and_small_frames_among_processes
    image = Tessel::Image.new(600, 500, fill: "#336699")
    frames = Array.new(12) do |index|
      # Every fourth frame changes everywhere, and is large enough for a process of its own.
      image = index % 4 == 3 ? Tessel::Image.new(600, 500, fill: [index * 20, 0, 0, 255]) : image.dup.fill_rect(index * 9, 40, 300, 200, [0, index * 20, 0, 255])
    end
    Dir.mktmpdir do |directory|
      ["a.gif", "a.png"].each do |name|
        alone, shared = %w[1 3].map { |jobs| File.join(directory, jobs + name) }
        Flipbook.write(alone, frames, fps: 10)
        Flipbook.write(shared, frames, fps: 10, jobs: 3)
        assert_equal File.binread(alone), File.binread(shared)
        assert_equal frames.map(&:bytes), Flipbook.read(shared).map(&:bytes)
      end
    end
  end

  def test_jobs_report_the_error_of_a_frame_and_keep_the_old_file
    Dir.mktmpdir do |directory|
      path = File.join(directory, "kept.gif")
      File.write(path, "old")
      error = assert_raise(ArgumentError) do
        Flipbook::GIF::Writer.open(path, width: 4, height: 3, palette: [[0, 0, 0], [255, 0, 0]], jobs: 2) do |writer|
          [[255, 0, 0, 255], [0, 0, 0, 0], [255, 0, 0, 255]].each { |color| writer.add(Tessel::Image.new(4, 3, fill: color), delay: 0.1) }
        end
      end
      assert_include error.message, "transparent palette entry"
      assert_equal [["kept.gif"], "old"], [Dir.children(directory), File.read(path)]
      # These frames are large enough for processes of their own.
      frames = [[255, 0, 0, 255], [0, 0, 0, 0], [255, 0, 0, 255]].map { |color| Tessel::Image.new(600, 500, fill: color) }
      error = assert_raise(ArgumentError) do
        Flipbook::GIF::Writer.open(path, width: 600, height: 500, palette: [[0, 0, 0], [255, 0, 0]], jobs: 2) { |writer| frames.each { |frame| writer.add(frame, delay: 0.1) } }
      end
      assert_include error.message, "transparent palette entry"
      assert_equal [["kept.gif"], "old"], [Dir.children(directory), File.read(path)]
    end
  end

  def test_streamed_gif_frames_can_share_a_palette
    images = [solid([255, 0, 0, 255]), solid([0, 0, 0, 0])]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shared.gif")
      Flipbook.write(path, images.each, fps: 10, palette: [[255, 0, 0], [0, 0, 255]])
      assert_equal images.map(&:bytes), Flipbook.read(path).map(&:bytes)
      error = assert_raise(ArgumentError) { Flipbook.write(path, images.each, fps: 10, palette: :global) }
      assert_include error.message, "needs all frames"
    end
  end

  def test_failed_streams_keep_the_old_file_and_leave_nothing_behind
    image = solid([255, 0, 0, 255])
    broken = Enumerator.new { |frames| frames << image; raise "camera unplugged" }
    Dir.mktmpdir do |directory|
      %w[gif apng].each do |extension|
        path = File.join(directory, "kept.#{extension}")
        File.write(path, "old")
        assert_raise(RuntimeError) { Flipbook.write(path, broken, fps: 10) }
        assert_raise(ArgumentError) { Flipbook.write(path, [].each, fps: 10) }
        assert_raise(ArgumentError) { Flipbook.write(path, [image, Tessel::Image.new(9, 9)].each, fps: 10) }
        assert_raise(ArgumentError) { Flipbook.write(path, [image, image].each, delay: [0.1]) }
        assert_raise(ArgumentError) { Flipbook.write(path, [image, image].each, delay: [0.1, 0.1, 0.1]) }
        assert_raise(TypeError) { Flipbook.write(path, [image, :frame].each, fps: 10) }
        assert_equal "old", File.read(path)
      end
      assert_equal %w[kept.apng kept.gif], Dir.children(directory).sort
    end
    assert_raise(TypeError) { Flipbook.write("frames.gif", image, fps: 10) }
    error = assert_raise(TypeError) { Flipbook.write("frames.gif", ["1.png"], fps: 10) }
    assert_match(/Flipbook\.read_images reads files/, error.message)
    error = assert_raise(Errno::ENOENT) { Flipbook.write("no/such/frames.gif", [image], fps: 10) }
    assert_equal "No such file or directory - no/such/frames.gif", error.message
  end

  def test_gif_delta_frames_are_cropped_and_identical_frames_round_trip
    first = Tessel::Image.new(8, 6, fill: [10, 20, 30, 255])
    second = first.dup
    second[6, 4] = [200, 100, 40, 255]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "delta.gif")
      Flipbook.write(path, [first, second, second], fps: 10)
      bytes = File.binread(path)
      descriptors = gif_descriptors(bytes)
      assert_equal [[0, 0, 8, 6], [6, 4, 1, 1], [0, 0, 1, 1]], descriptors
      assert_equal [first.bytes, second.bytes, second.bytes], Flipbook.read(path).map(&:bytes)

      full_path = File.join(directory, "full.gif")
      Flipbook.write(full_path, [first, second, second], fps: 10, optimize: false)
      assert_operator bytes.bytesize, :<, File.size(full_path)
    end
  end

  def test_gif_delta_frames_leave_unchanged_pixels_alone
    random = Random.new(3)
    noise = Tessel::Image.from_rgba(24, 24, Array.new(24 * 24) { [40, 90, 200, 30].map { |channel| channel + random.rand(9) }.fill(255, 3) }.flatten.pack("C*"))
    corners = noise.dup
    corners[0, 0] = [255, 0, 0, 255]
    corners[23, 23] = [255, 0, 0, 255]

    { global: 256, per_frame: 16 }.each do |palette, colors|
      Dir.mktmpdir do |directory|
        path = File.join(directory, "changes.gif")
        Flipbook.write(path, [noise, corners], fps: 10, palette:, colors:)
        first, second = Flipbook.read(path)
        changed = (0...576).reject { |index| first[index % 24, index / 24] == second[index % 24, index / 24] }
        assert_equal [0, 575], changed, palette
        assert_equal [255, 0, 0, 255], second[23, 23]
        single = File.join(directory, "single.gif")
        Flipbook.write(single, [noise], fps: 10, palette:, colors:)
        assert_operator File.size(path) - File.size(single), :<, 150
      end
    end
  end

  def test_apng_delta_frames_store_only_changed_pixels
    random = Random.new(3)
    noise = Tessel::Image.from_rgba(24, 24, Array.new(24 * 24) { [random.rand(256), random.rand(256), random.rand(256), 255] }.flatten.pack("C*"))
    corners = noise.dup
    corners[0, 0] = corners[23, 23] = [255, 0, 0, 255]
    faded = corners.dup
    faded[0, 0] = [255, 0, 0, 90]
    faded[23, 23] = [0, 0, 0, 0]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "changes.png")
      Flipbook.write(path, [noise, corners, faded, noise], fps: 10)
      assert_equal [noise, corners, faded, noise].map(&:bytes), Flipbook.read(path).map(&:bytes)

      pair = File.join(directory, "pair.png")
      Flipbook.write(pair, [noise, corners], fps: 10)
      single = File.join(directory, "single.png")
      Flipbook.write(single, [noise], fps: 10)
      assert_operator File.size(pair) - File.size(single), :<, 200
    end
  end

  def test_fuzz_keeps_pixels_that_hardly_changed
    random = Random.new(5)
    still = Array.new(32 * 32) { [random.rand(20..235), random.rand(20..235), random.rand(20..235)] }
    noisy = lambda do
      pixels = still.flat_map { |color| color.map { |channel| channel + random.rand(-2..2) } << 255 }
      Tessel::Image.from_rgba(32, 32, pixels.pack("C*"))
    end
    frames = Array.new(4) { |index| noisy.call.fill_rect(index * 8, 0, 8, 8, "#ff0000") }

    Dir.mktmpdir do |directory|
      %w[gif png].each do |extension|
        path = File.join(directory, "fuzz.#{extension}")
        Flipbook.write(path, frames, fps: 10)
        exact_size = File.size(path)
        Flipbook.write(path, frames, fps: 10, fuzz: 4)
        assert_operator File.size(path), :<, exact_size / 2
        streamed = File.join(directory, "streamed.#{extension}")
        Flipbook.write(streamed, frames.each_entry, fps: 10, fuzz: 4, jobs: 2)
        second, third = Flipbook.read(streamed).values_at(1, 2)
        assert_equal second[31, 31], third[31, 31]
        assert_equal [255, 0, 0, 255], third[16, 0]
      end
      read = Flipbook.read(File.join(directory, "fuzz.png"))
      assert_equal 4, frames.zip(read).map { |frame, result| channel_differences(frame, result).max }.max
    end
  end

  def test_fuzz_follows_slow_changes_and_every_change_of_alpha
    grays = [100, 103, 106, 109, 112]
    fade = grays.map { |gray| Tessel::Image.new(2, 1, fill: [gray, 50, 50, 255]) }
    alphas = [200, 201, 0].map { |alpha| Tessel::Image.new(2, 1, fill: [100, 50, 50, alpha]) }
    corners = [[0, 0, 0, 255], [255, 255, 255, 255], [0, 255, 0, 255]].map { |color| Tessel::Image.new(2, 1, fill: color) }
    Dir.mktmpdir do |directory|
      path = File.join(directory, "fade.png")
      Flipbook.write(path, fade, fps: 10, fuzz: 5)
      assert_equal [100, 100, 106, 106, 112], Flipbook.read(path).map { |frame| frame[0, 0][0] }
      Flipbook.write(path, alphas, fps: 10, fuzz: 5)
      assert_equal [200, 201, 0], Flipbook.read(path).map { |frame| frame[0, 0][3] }
      Flipbook.write(path, corners, fps: 10, fuzz: 254)
      assert_equal corners.map(&:bytes), Flipbook.read(path).map(&:bytes)
      Flipbook.write(path, corners, fps: 10, fuzz: 255)
      assert_equal [corners.first.bytes] * 3, Flipbook.read(path).map(&:bytes)

      ["fade.png", "fade.gif"].each do |name|
        [-1, 256, 1.5, nil].each { |fuzz| assert_raise(ArgumentError) { Flipbook.write(File.join(directory, name), fade, fps: 10, fuzz:) } }
      end
    end
  end

  def test_gif_needs_no_free_color_for_translucent_pixels_that_stay_visible
    image = Tessel::Image.new(2, 1)
    image[0, 0], image[1, 0] = [0, 0, 0, 200], [255, 0, 0, 200]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "a.gif")
      Flipbook.write(path, [image], fps: 10, colors: 2)
      assert_equal [[0, 0, 0, 255], [255, 0, 0, 255]], Flipbook.read(path).first.then { |frame| [frame[0, 0], frame[1, 0]] }
    end
  end

  def test_gif_accepts_a_full_custom_palette
    palette = Array.new(256) { |index| [index, 255 - index, 0] }
    frames = [solid([0, 255, 0, 255]), solid([255, 0, 0, 255])]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "full-palette.gif")
      Flipbook.write(path, frames, fps: 10, palette:, dither: :none)
      assert_equal frames.map(&:bytes), Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_transparency_clears_previous_frames_for_global_and_streaming_palettes
    first = Tessel::Image.new(4, 3, fill: [255, 0, 0, 255])
    transparent = Tessel::Image.new(4, 3)
    last = Tessel::Image.new(4, 3, fill: [0, 0, 255, 255])

    Dir.mktmpdir do |directory|
      global_path = File.join(directory, "global.gif")
      Flipbook.write(global_path, [first, transparent, last], fps: 10)
      assert_equal [first.bytes, transparent.bytes, last.bytes], Flipbook.read(global_path).map(&:bytes)

      local_path = File.join(directory, "local.gif")
      Flipbook::GIF::Writer.open(local_path, width: 4, height: 3, palette: :per_frame) do |writer|
        [first, transparent, last].each { |image| writer.add(image, delay: 0.1) }
      end
      assert_equal [first.bytes, transparent.bytes, last.bytes], Flipbook.read(local_path).map(&:bytes)
    end
  end

  def test_gif_keeps_the_colors_beside_transparent_pixels_in_images_of_any_size
    (1..6).each do |width|
      image = Tessel::Image.from_rgba(width, 1, Array.new(width) { |x| x == width / 2 ? [0, 0, 0, 0] : [x * 40, 200, 9, 255] }.flatten.pack("C*"))
      io = StringIO.new("".b)
      writer = Flipbook::GIF::Writer.new(io, width: width, height: 1)
      2.times { writer.add(image, delay: 0.1) }
      writer.close
      Dir.mktmpdir do |directory|
        path = File.join(directory, "small.gif")
        File.binwrite(path, io.string)
        assert_equal [image.bytes] * 2, Flipbook.read(path).map(&:bytes)
      end
    end
  end

  def test_gif_reader_keeps_transparency_when_background_uses_another_color
    transparent = Tessel::Image.new(2, 1, fill: [255, 0, 0, 255])
    transparent[1, 0] = [0, 0, 0, 0]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "background.gif")
      Flipbook.write(path, [transparent, transparent], fps: 10)
      bytes = File.binread(path)
      bytes.setbyte(11, 0)
      File.binwrite(path, bytes)

      assert_equal [transparent.bytes, transparent.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_writer_stays_usable_after_rejecting_a_delay
    image = solid([255, 0, 0, 255])
    Dir.mktmpdir do |directory|
      path = File.join(directory, "rejected.gif")
      Flipbook::GIF::Writer.open(path, width: 2, height: 1) do |writer|
        writer.add(image, delay: 0.1)
        assert_raise(ArgumentError) { writer.add(image, delay: 700) }
      end
      assert_equal [image.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_write_preserves_transparency_with_per_frame_palettes
    first = solid([255, 0, 0, 255])
    second = solid([0, 0, 255, 255])
    second[0, 0] = [0, 0, 0, 0]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "per-frame.gif")
      Flipbook.write(path, [first, second], fps: 10, palette: :per_frame)
      assert_equal [first.bytes, second.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_reader_applies_restore_to_previous_disposal
    first = Tessel::Image.new(3, 2, fill: [255, 0, 0, 255])
    second = first.dup
    second[1, 0] = [0, 0, 255, 255]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "restore.gif")
      Flipbook.write(path, [first, second], fps: 10, palette: [[0, 255, 0], [255, 0, 0], [0, 0, 255]], dither: :none)
      bytes = File.binread(path)
      control = bytes.index("!\xF9\x04".b) + 3
      bytes.setbyte(control, (bytes.getbyte(control) & 0xe3) | (3 << 2))
      bytes.setbyte(11, 0)
      File.binwrite(path, bytes)

      restored = Tessel::Image.new(3, 2)
      restored[1, 0] = [0, 0, 255, 255]
      assert_equal [first.bytes, restored.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_reader_clears_opaque_frames_to_transparent_as_browsers_do
    first = solid([255, 0, 0, 255])
    second = first.dup
    second[1, 0] = [0, 0, 255, 255]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "clear.gif")
      Flipbook.write(path, [first, second], fps: 10, palette: [[0, 255, 0], [255, 0, 0], [0, 0, 255]], dither: :none)
      bytes = File.binread(path)
      control = bytes.index("!\xF9\x04".b) + 3
      bytes.setbyte(control, 2 << 2)
      File.binwrite(path, bytes)

      cleared = Tessel::Image.new(first.width, first.height)
      cleared[1, 0] = [0, 0, 255, 255]
      assert_equal [first.bytes, cleared.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_reader_accepts_a_transparent_index_outside_the_palette
    image = solid([255, 0, 0, 255])
    Dir.mktmpdir do |directory|
      path = File.join(directory, "index.gif")
      Flipbook.write(path, [image], fps: 10)
      bytes = File.binread(path)
      control = bytes.index("!\xF9\x04".b) + 3
      bytes.setbyte(control, bytes.getbyte(control) | 1)
      bytes.setbyte(control + 3, 255)
      File.binwrite(path, bytes)

      assert_equal [image.bytes], Flipbook.read(path).map(&:bytes)
    end
  end

  def test_gif_reader_accepts_small_faults
    # With a code size of 7, each code is one byte: clear, the pixels 1, 2, 3, and 1, and the end.
    read = lambda do |frame: [0, 0, 2, 2], disposal: 0, flags: 0, transparent: 0, size: 7, data: [128, 1, 2, 3, 1, 129].pack("C*")|
      control = [0x21, 0xf9, 4, disposal << 2 | flags, 10, transparent, 0].pack("C4vC2")
      palette = [0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255].pack("C*")
      blocks = [0x2c, *frame, 0, size, data.bytesize].pack("Cv4C3") + data + "\0"
      Flipbook::GIF::Reader.new("GIF89a".b + [2, 2, 0x81, 0, 0].pack("v2C3") + palette + (control + blocks) * 2 + ";").read
    end
    red, green, blue, clear = [255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [0, 0, 0, 0]
    colors = ->(image) { [[0, 0], [1, 0], [0, 1], [1, 1]].map { |x, y| image[x, y] } }

    assert_equal [red, green, blue, red], colors.call(read.call.last)
    assert_equal [clear, red, clear, blue], colors.call(read.call(frame: [1, 0, 2, 2]).last)
    assert_equal [clear] * 4, colors.call(read.call(frame: [5, 5, 2, 2]).last)
    assert_equal [red, green, clear, clear], colors.call(read.call(frame: [0, 0, 2, 1]).last)
    # After its time, a frame is replaced by transparent pixels or by what was there before, or it stays.
    whole, part = [[0, 0, 2, 2], [1, 2, 3, 1]], [[0, 0, 1, 1], [3]]
    shown = lambda do |disposal|
      blocks = [[whole, 0], [part, disposal], [[[1, 1, 1, 1], [2]], 0]].map { |(place, indices), method| [0x21, 0xf9, 4, method << 2, 10, 0, 0, 0x2c, *place, 0].pack("C4vC2Cv4C") + "\x02" + Flipbook::GIF::LZW.encode(indices.pack("C*"), 2) }
      Flipbook::GIF::Reader.new("GIF89a".b + [2, 2, 0x81, 0, 0].pack("v2C3") + [0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255].pack("C*") + blocks.join + ";").read.last
    end
    { 0 => blue, 1 => blue, 2 => clear, 3 => red, 4 => red, 5 => blue, 6 => blue, 7 => blue }.each { |disposal, color| assert_equal [color, green, blue, green], colors.call(shown.call(disposal)), disposal.to_s }
    [[5, 0], [0, 5]].each { |x, y| assert_equal [clear] * 4, colors.call(read.call(frame: [x, y, 2, 2]).last) }
    # The parts outside of the canvas may have transparent pixels.
    assert_equal [clear, clear, clear, red], colors.call(read.call(frame: [1, 1, 2, 2], flags: 1).last)
    assert_equal [clear, clear, clear, blue], colors.call(read.call(frame: [1, 0, 2, 2], flags: 1, transparent: 1).last)
    assert_equal [red, clear, clear, clear], colors.call(read.call(frame: [0, 0, 2, 1], flags: 1, transparent: 2).last)
    [[5, 0], [0, 5]].each { |x, y| assert_equal [clear] * 4, colors.call(read.call(frame: [x, y, 2, 2], flags: 1).last) }
    [4, 5, 7].each { |disposal| assert_equal [red, green, blue, red], colors.call(read.call(disposal: disposal).last) }
    # The codes have 12 bits: clear, 1, 2, 3, 1, and the end.
    codes = [2048, 1, 2, 3, 1, 2049].each_with_index.sum { |code, index| code << (index * 12) }
    assert_equal [red, green, blue, red], colors.call(read.call(size: 11, data: codes.digits(256).pack("C*")).last)
    assert_raise(Flipbook::Error) { read.call(size: 11, data: [2048 | 300 << 12].pack("V")) }
    assert_raise(Flipbook::Error) { read.call(frame: [0, 0, 2, 3]) }
    assert_raise(Flipbook::Error) { read.call(frame: [0, 0, 60_000, 60_000]) }
  end

  def test_gif_reader_names_the_fault_of_a_file
    header = ->(width: 1, height: 1, flags: 0x80, signature: "GIF89a") { signature.b + [width, height, flags, 0, 0].pack("v2C3") + ("\0" * (flags < 0x80 ? 0 : 6)) }
    # With a code size of 2, a code has three bits. 4 clears the dictionary, and 5 ends the data.
    codes = ->(*numbers) { numbers.each_with_index.sum { |code, index| code << (index * 3) }.digits(256).pack("C*").then { |data| data.bytesize.chr + data + "\0" }.b }
    frame = ->(width: 1, height: 1, size: 2, data: codes.(4, 0, 5)) { ",".b + [0, 0, width, height, 0, size].pack("v4C2") + data }
    whole = header.() + frame.() + ";"
    assert_equal 1, Flipbook::GIF::Reader.new(whole).read.length
    # Some files begin without clearing the dictionary, use a code size of 1, or leave the end out.
    [frame.(width: 3, data: codes.(0, 6, 5)), frame.(width: 3, size: 1, data: "\x02\x02\x03\0".b), frame.(width: 3, size: 7, data: "\x04\x80\0\0\0\0".b)].each do |blocks|
      assert_equal [0x000000ff] * 3, Flipbook::GIF::Reader.new(header.(width: 3) + blocks + ";").read.first.bytes.unpack("N*")
    end
    {
      header.(signature: "GIF88a") + frame.() + ";" => "invalid GIF signature",
      header.(width: 0) + frame.() + ";" => "invalid GIF dimensions",
      header.(height: 0) + frame.() + ";" => "invalid GIF dimensions",
      header.() + "!\xF9\x05\0\0\0\0\0".b + frame.() + ";" => "invalid GIF graphic control extension",
      header.() + "!\xF9\x04\0\0\0\0\x01".b + frame.() + ";" => "invalid GIF graphic control terminator",
      header.() + frame.(width: 0) + ";" => "invalid GIF image dimensions",
      header.() + frame.(height: 0) + ";" => "invalid GIF image dimensions",
      header.(flags: 1) + frame.() + ";" => "GIF frame has no color table",
      header.() + frame.(size: 0) + ";" => "invalid GIF LZW code size",
      header.() + frame.(size: 12) + ";" => "invalid GIF LZW code size",
      header.() + frame.(data: codes.(4, 2, 5)) + ";" => "GIF palette index is out of range",
      header.() + frame.(data: codes.(4, 5)) + ";" => "truncated GIF LZW data",
      header.() + frame.(data: "\0".b) + ";" => "truncated GIF LZW data",
      header.() + frame.(data: codes.(4, 6)) + ";" => "invalid GIF LZW code",
      header.() + frame.(data: codes.(4, 7)) + ";" => "invalid GIF LZW code",
      header.() + ";" => "GIF contains no frames",
      header.() + "*" => "invalid GIF block marker 0x2a",
      whole.chop => "truncated GIF data"
    }.each do |bytes, message|
      assert_equal message, assert_raise(Flipbook::Error, message) { Flipbook::GIF::Reader.new(bytes).read }.message
    end
  end

  def test_gif_reader_reads_loop_counts_and_keeps_its_limits
    data = "\x02".b + Flipbook::GIF::LZW.encode("\1", 2)
    # The lowest bits of the flags tell the size of a palette only when there is one.
    local = ",".b + [1, 1, 1, 1, 0x80].pack("v4C") + [0, 0, 0, 1, 2, 3].pack("C*") + data
    global = ",".b + [1, 1, 1, 1, 1].pack("v4C") + data
    info = ->(extension) { Flipbook::GIF::Reader.new("GIF89a".b + [2, 2, 1, 0, 0].pack("v2C3") + extension.b + local + ";").info[:loop] }
    assert_equal [0.1, 0.02], [local, "!\xF9\x04\0\x02\0\0\0".b + local].map { |frame| Flipbook::GIF::Reader.new("GIF89a".b + [2, 2, 1, 0, 0].pack("v2C3") + frame + ";").info[:duration].to_f }
    # A control block counts for one frame.
    assert_equal [0.02, 0.1], Flipbook::GIF::Reader.new("GIF89a".b + [2, 2, 1, 0, 0].pack("v2C3") + "!\xF9\x04\0\x02\0\0\0".b + (local * 2) + ";").tap(&:read).delays.map(&:to_f)
    { "NETSCAPE2.0\x03\x01\x05\0" => 5, "NETSCAPE2.0\x03\x01\0\x01" => 256, "NETSCAPE2.0\x03\x01\0\0" => true, "NETSCAPE2.0\x03\x02\x05\0" => false,
      "NETSCAPE2.0\x02\x01\x05" => false, "ANIMEXTS1.0\x03\x01\x05\0" => false }.each do |content, expected|
      assert_equal expected, info.("!\xFF\x0B".b + content.b + "\0"), content
    end

    gif = "GIF89a".b + [2, 2, 0x80, 0, 0].pack("v2C3") + [9, 9, 9, 7, 8, 9].pack("C*") + local + global + ";"
    read = ->(**limits) { Flipbook::GIF::Reader.new(gif, **limits).read.map { |image| image[1, 1] } }
    assert_equal [[1, 2, 3, 255], [7, 8, 9, 255]], read.(max_pixels: 4, max_frames: 2, max_total_pixels: 8)
    { max_pixels: 3, max_frames: 1, max_total_pixels: 7 }.each do |name, limit|
      assert_raise(Flipbook::Error, name.to_s) { read.(name => limit) }
      assert_equal "limits must be positive", assert_raise(ArgumentError) { read.(name => 0) }.message
    end
  end

  def test_gif_writer_writes_exactly_these_bytes
    red, blue, clear = [255, 0, 0, 255], [0, 0, 255, 255], [0, 0, 0, 0]
    image = ->(*colors) { Tessel::Image.from_rgba(colors.length, 1, colors.flatten.pack("C*")) }
    write = lambda do |frames, **options|
      io = StringIO.new("".b)
      writer = Flipbook::GIF::Writer.new(io, width: 3, height: 1, dither: :none, **options)
      frames.each { |frame| writer.add(frame, delay: 0.1) }
      writer.close
      io.string
    end
    # The parts of each frame: how it is replaced and whether it has a transparent color, that color, its place, and its pixels.
    frame = ->(control, index, left, width, flags, palette, pixels) { "!\xF9\x04".b + [control, 10, index, 0].pack("CvC2") + "," + [left, 0, width, 1, flags].pack("v4C") + palette.pack("C*") + "\x02" + Flipbook::GIF::LZW.encode(pixels.pack("C*"), 2) }
    palette = [255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0]
    frames = [image.(red, red, blue), image.(blue, red, red), image.(blue, clear, red), image.(blue, red, red)]
    global = "GIF89a".b + [3, 1, 0xF1, 2, 0].pack("v2C3") + palette.pack("C*") + "!\xFF\x0BNETSCAPE2.0\x03\x01\x05\0\0".b +
             frame.(1 << 2, 0, 0, 3, 0, [], [0, 0, 1]) + frame.(2 << 2 | 1, 2, 0, 3, 0, [], [1, 2, 0]) + frame.(2 << 2 | 1, 2, 0, 3, 0, [], [1, 2, 0]) + frame.(1 << 2, 0, 0, 3, 0, [], [1, 0, 0]) + ";"
    last = frame.(2 << 2 | 1, 2, 0, 3, 0, [], [1, 2, 0]) + ";"
    assert_equal last, write.(frames.first(3), palette: palette.each_slice(3).first(3), transparent_index: 2).byteslice(-last.bytesize..)
    # A frame that clears its area names the transparent color, even when it has no such pixel.
    first = frame.(2 << 2 | 1, 2, 0, 3, 0, [], [0, 0, 1])
    assert_equal first, write.([frames[0], frames[2]], palette: palette.each_slice(3).first(3), transparent_index: 2, loop: false).byteslice(25, first.bytesize)
    assert_equal global, write.(frames, palette: palette.each_slice(3).first(3), transparent_index: 2, loop: 5)
    assert_equal frames.map(&:bytes), Flipbook::GIF::Reader.new(global).read.map(&:bytes)

    local = "GIF89a".b + [3, 1, 0xF0, 0, 0].pack("v2C3") + ("\0" * 6) +
            frame.(1 << 2, 0, 0, 3, 0x80, [0, 0, 0, 255, 0, 0], [1, 1, 1]) + frame.(1 << 2, 0, 1, 1, 0x80, [0, 0, 0, 0, 0, 255], [1]) + frame.(1 << 2 | 1, 0, 0, 1, 0x80, [0, 0, 0, 0, 0, 0], [0]) + ";"
    still = image.(red, blue, red)
    assert_equal local, write.([image.(red, red, red), still, still], loop: false)
    # Without a free color, a frame repeats all pixels of its rectangle.
    last = frame.(1 << 2, 0, 0, 3, 0, [], [1, 1, 1]) + ";"
    assert_equal last, write.([still, image.(blue, blue, blue)], palette: palette.each_slice(3).first(2)).byteslice(-last.bytesize..)
  end

  def test_gif_writer_takes_long_delays_and_warns_once_about_short_ones
    messages = lambda do |*delays|
      writer = Flipbook::GIF::Writer.new(StringIO.new("".b), width: 2, height: 1)
      written = []
      writer.define_singleton_method(:warn) { |message| written << message }
      delays.each { |delay| writer.add(solid([255, 0, 0, 255]), delay:) }
      written
    end
    assert_empty messages.(655.35, Rational(1, 50))
    assert_equal ["Flipbook: delays below 1/50 second may be clamped by GIF viewers"], messages.(0.1, 0.01, 0.1, 0.01)
  end

  def test_gif_frames_with_few_colors_keep_them
    three = Tessel::Image.from_rgba(3, 1, [250, 0, 0, 255, 200, 0, 0, 255, 0, 0, 99, 255].pack("C*"))
    Dir.mktmpdir do |directory|
      path = File.join(directory, "few.gif")
      [:global, :per_frame].each do |palette|
        Flipbook.write(path, [three], fps: 10, colors: 4, palette:)
        assert_equal three.bytes, Flipbook.read(path).first.bytes
        Flipbook.write(path, [three.crop(1, 0, 2, 1)], fps: 10, colors: 3, palette:)
        assert_equal three.crop(1, 0, 2, 1).bytes, Flipbook.read(path).first.bytes
      end
    end
  end

  def test_gif_palettes_get_a_transparent_entry_only_when_they_need_it
    image = Tessel::Image.from_rgba(16, 16, Array.new(256) { |index| [index, 255 - index, 90, 255] }.flatten.pack("C*"))
    other = image.dup.fill_rect(0, 0, 1, 1, "#ffffff")
    clear = image.dup.fill_rect(0, 0, 1, 1, [0, 0, 0, 0], blend: :copy)
    colors = Array.new(256) { |index| [index, 1, 2] }
    Dir.mktmpdir do |directory|
      path = File.join(directory, "entries.gif")
      # Each case has the number of entries, and the index of the transparent one.
      [[[image], {}, 256, 0], [[image, other], {}, 256, 255], [[image, other], { optimize: false }, 256, 0], [[image, other], { colors: 4 }, 8, 4], [[image, clear], { colors: 4 }, 4, 3],
       [[image], { palette: colors.first(4) }, 4, 0], [[image, other], { palette: colors.first(3) }, 4, 3], [[image, other], { palette: colors.first(4), optimize: false }, 4, 0],
       [[image, other], { palette: colors.first(255) }, 256, 255], [[image, other], { palette: colors }, 256, 0], [[clear], { palette: colors.first(255) }, 256, 255],
       [[image, other].each, { palette: colors.first(255) }, 256, 255], [[image, other].each, { palette: colors }, 256, 0]].each do |frames, options, entries, index|
        Flipbook.write(path, frames, fps: 10, **options)
        bytes = File.binread(path)
        assert_equal [entries, index], [2 << (bytes.getbyte(10) & 7), bytes.getbyte(11)], options.inspect
        assert_equal [0, 0, 0], bytes.unpack("@#{13 + (index * 3)}C3") if index.positive?
      end
    end
  end

  def test_gif_reader_rejects_truncated_and_over_limit_files
    image = solid([255, 0, 0, 255])
    Dir.mktmpdir do |directory|
      path = File.join(directory, "small.gif")
      Flipbook.write(path, [image, image], fps: 10)
      bytes = File.binread(path)
      assert_raise(Flipbook::Error) { Flipbook::GIF::Reader.new(bytes.byteslice(0, bytes.bytesize - 1)).read }
      assert_raise(Flipbook::Error) { Flipbook::GIF::Reader.new(bytes, max_pixels: 1).read }
      assert_raise(Flipbook::Error) { Flipbook.read(path, max_frames: 1) }
      assert_raise(Flipbook::Error) { Flipbook.read(path, max_total_pixels: 1) }
    end
  end

  def test_apng_writes_valid_chunks_delays_and_optimized_frames
    first = Tessel::Image.new(8, 6, fill: [255, 0, 0, 255])
    second = first.dup
    second[6, 4] = [0, 0, 255, 255]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "animation.png")
      Flipbook.write(path, [first, second, second], fps: 30)
      chunks = png_chunks(File.binread(path))
      controls = chunks.select { |type, _| type == "fcTL" }.map(&:last)
      data = chunks.select { |type, _| type == "fdAT" }.map(&:last)

      assert_equal 3, chunks.find { |type, _| type == "acTL" }.last.unpack1("N")
      assert_equal [0, 1, 3], controls.map { |chunk| chunk.unpack1("N") }
      assert_equal [2, 4], data.map { |chunk| chunk.unpack1("N") }
      assert_equal [[8, 6, 0, 0], [1, 1, 6, 4], [1, 1, 0, 0]], controls.map { |chunk| chunk.byteslice(4, 16).unpack("N4") }
      assert_equal [[1, 30], [1, 30], [1, 30]], controls.map { |chunk| chunk.byteslice(20, 4).unpack("n2") }
      assert_equal first.bytes, Tessel.decode(File.binread(path)).bytes
      chunks.each { |type, data_bytes| assert_equal Zlib.crc32(type + data_bytes), chunk_crc(File.binread(path), type, data_bytes) }

      full_path = File.join(directory, "full.png")
      Flipbook.write(full_path, [first, second, second], fps: 30, optimize: false)
      assert_operator File.size(path), :<, File.size(full_path)
    end
  end

  def test_read_animation_round_trips_apng_frames_delays_and_loop
    first = Tessel::Image.new(4, 3, fill: [255, 0, 0, 255])
    second = first.dup
    second[2, 1] = [0, 0, 0, 0]
    third = second.dup
    third[0, 2] = [0, 0, 255, 255]
    delays = [Rational(1, 30), Rational(2, 1), Rational(1, 4)]
    # A file holds numbers up to 65535.
    { Rational(65_536, 65_535) => Rational(65_535, 65_534), Rational(1, 65_536) => Rational(1, 65_535), Rational(65_535) => Rational(65_535), Rational(1, 65_535) => Rational(1, 65_535) }.each do |given, stored|
      io = StringIO.new("".b)
      Flipbook::APNG::Writer.new(io, width: 1, height: 1).add(Tessel::Image.new(1, 1), delay: given).close
      assert_equal [stored], Flipbook::APNG::Reader.new(io.string).tap(&:read).delays
    end
    Dir.mktmpdir do |directory|
      path = File.join(directory, "animation.png")
      { true => true, false => false, 1 => false, 3 => 3 }.each do |written, read|
        Flipbook.write(path, [first, second, third], delay: delays, loop: written)
        animation = Flipbook.read_animation(path)

        assert_equal [first, second, third].map(&:bytes), animation.frames.map(&:bytes)
        assert_equal delays, animation.delays
        assert_equal read, animation.loop
      end
      assert_equal 3, Flipbook.read(path).length
    end
  end

  def test_read_animation_reports_gif_delays_and_loop
    frames = [solid([255, 0, 0, 255]), solid([0, 0, 255, 255])]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "animation.gif")
      { true => true, false => false, 5 => 5 }.each do |written, read|
        Flipbook.write(path, frames, delay: [0.25, 1.5], loop: written)
        animation = Flipbook.read_animation(path)

        assert_equal frames.map(&:bytes), animation.frames.map(&:bytes)
        assert_equal [Rational(1, 4), Rational(3, 2)], animation.delays
        assert_equal read, animation.loop
      end

      bytes = File.binread(path)
      bytes[bytes.index("!\xF9\x04".b) + 4, 2] = "\0\0"
      File.binwrite(path, bytes)
      assert_equal [Rational(1, 10), Rational(3, 2)], Flipbook.read_animation(path).delays
    end
  end

  def test_apng_reader_applies_blend_and_disposal
    red = [255, 0, 0, 255]
    blue = [0, 0, 255, 255]
    clear = [0, 0, 0, 0]
    frames = [
      [0, 0, 0, 0, [red, red, red]],
      [1, 0, 2, 1, [clear, blue]],
      [0, 0, 1, 0, [blue]],
      [1, 0, 0, 0, [clear]]
    ]
    bytes = apng(3, 1, frames)

    images = Flipbook::APNG::Reader.new(bytes).read

    assert_equal [[red, red, red], [red, red, blue], [blue, red, red], [clear, clear, red]],
                 images.map { |image| 3.times.map { |x| image[x, 0] } }
  end

  def test_apng_reader_skips_a_default_image_outside_the_animation
    bytes = apng(1, 1, [[0, 0, 0, 0, [[0, 0, 255, 255]]]], default: [[255, 0, 0, 255]])

    assert_equal [[0, 0, 255, 255]], Flipbook::APNG::Reader.new(bytes).read.map { |image| image[0, 0] }
  end

  def test_apng_reader_rejects_malformed_and_over_limit_files
    image = [[255, 0, 0, 255]]
    valid = apng(1, 1, [[0, 0, 0, 0, image], [0, 0, 0, 0, image]])
    corrupted = valid.dup
    corrupted.setbyte(valid.index("fcTL") + 8, 9)

    [
      valid.byteslice(0, valid.bytesize - 1),
      corrupted,
      apng(1, 1, [[1, 0, 0, 0, image]]),
      apng(1, 1, [[0, 0, 3, 0, image]]),
      apng(1, 1, [[0, 0, 0, 0, image + image]]),
      Tessel::PNG.encode(solid([255, 0, 0, 255]))
    ].each { |bytes| assert_raise(Flipbook::Error) { Flipbook::APNG::Reader.new(bytes).read } }
    { max_frames: 1, max_total_pixels: 1 }.each do |limit, value|
      assert_raise(Flipbook::Error) { Flipbook::APNG::Reader.new(valid, limit => value).read }
    end
    assert_raise(Flipbook::Error) { Flipbook::APNG::Reader.new(apng(2, 1, [[0, 0, 0, 0, image + image]]), max_pixels: 1).read }
    assert_equal 2, Flipbook::APNG::Reader.new(valid, max_pixels: 1, max_frames: 2, max_total_pixels: 2).read.length
    %i[max_pixels max_frames max_total_pixels].each { |limit| assert_raise(ArgumentError) { Flipbook::APNG::Reader.new(valid, limit => 0) } }
  end

  def test_apng_reader_names_the_fault_of_a_file
    pixel = [[255, 0, 0, 255]]
    build = ->(chunks) { chunks.each_with_object(Tessel::SIGNATURE.dup) { |(type, data), png| Tessel::PNG::Chunk.write(png, type, data) } }
    valid = png_chunks(apng(1, 1, [[0, 0, 0, 0, pixel], [0, 0, 0, 0, pixel]]))
    header, control, first, image, second, data, finish = valid
    message = ->(bytes) { assert_raise(Flipbook::Error) { Flipbook::APNG::Reader.new(bytes).read }.message }
    size = ->(width, height) { ["IHDR", [width, height].pack("N2") + header[1].byteslice(8..)] }
    place = ->(*numbers) { ["fcTL", [0, *numbers].pack("N5") + first[1].byteslice(20..)] }
    {
      [control, header, *valid.drop(2)] => "PNG is missing IHDR", [header, header, *valid.drop(1)] => "invalid PNG header",
      [["IHDR", header[1].chop], *valid.drop(1)] => "invalid PNG header", [["IHDR", "#{header[1]}\0"], *valid.drop(1)] => "invalid PNG header",
      [size.call(0, 1), *valid.drop(1)] => "invalid APNG dimensions", [size.call(1, 0), *valid.drop(1)] => "invalid APNG dimensions",
      [size.call(20_000, 20_000), *valid.drop(1)] => "invalid APNG dimensions",
      [header, ["acTL", "#{control[1]}\0"], *valid.drop(2)] => "invalid APNG animation control", [header, ["acTL", control[1].chop], *valid.drop(2)] => "invalid APNG animation control",
      [header, ["acTL", [0, 0].pack("N2")], image, finish] => "APNG contains no frames", [header, image, finish] => "PNG contains no animation",
      [header, ["acTL", [3, 0].pack("N2")], *valid.drop(2)] => "APNG frame count does not match its control chunk",
      [header, control, ["fcTL", first[1].chop], *valid.drop(3)] => "invalid APNG frame control", [header, control, ["fcTL", "#{first[1]}\0"], *valid.drop(3)] => "invalid APNG frame control",
      [header, control, image, data, finish] => "invalid APNG frame data", [header, control, first, image, second, ["fdAT", "\0\0\2"], finish] => "invalid APNG frame data",
      [header, control, first, image, second, ["fdAT", [3].pack("N") + data[1].byteslice(4..)], finish] => "APNG chunks are out of order",
      [header, control, first, image, second, ["fdAT", [2].pack("N")], finish] => /\Ainvalid APNG frame: /,
      **[[3, 0], [0, 2]].to_h { |operation| [[header, control, ["fcTL", first[1].byteslice(0, 24) + operation.pack("C2")], *valid.drop(3)], "unsupported APNG frame operation"] },
      **[[0, 1, 0, 0], [1, 0, 0, 0], [2, 1, 0, 0], [1, 2, 0, 0], [1, 1, 1, 0], [1, 1, 0, 1]].to_h { |numbers| [[header, control, place.call(*numbers), *valid.drop(3)], "APNG frame rectangle is outside the canvas"] }
    }.each { |chunks, expected| assert_operator expected, :===, message.call(build.call(chunks)), chunks.map(&:first).join(" ") }

    whole = build.call(valid)
    assert_equal "invalid PNG signature", message.call("\0#{whole}".b)
    assert_equal "truncated APNG data", message.call(whole.byteslice(0, whole.bytesize - 12))
    assert_equal "truncated APNG data", message.call(whole.byteslice(0, whole.bytesize - 1))
    wrong = whole.dup.tap { |bytes| bytes.setbyte(-1, bytes.getbyte(-1) ^ 1) }
    assert_equal "APNG CRC mismatch", message.call(wrong)
    # Browsers read a denominator of zero as 100.
    timed = [header, control, ["fcTL", first[1].dup.tap { |bytes| bytes[20, 4] = [7, 0].pack("n2") }], *valid.drop(3)]
    assert_equal [Rational(7, 100), Rational(1, 10)], Flipbook::APNG::Reader.new(build.call(timed)).tap(&:read).delays
  end

  def test_a_picture_can_change_after_it_was_added
    Dir.mktmpdir do |directory|
      [[Flipbook::GIF::Writer, "a.gif"], [Flipbook::APNG::Writer, "a.png"]].each do |kind, name|
        path = File.join(directory, name)
        image = Tessel::Image.new(4, 1, fill: "#ff0000")
        kind.open(path, width: 4, height: 1) do |writer|
          4.times { |x| writer.add(image.fill_rect(x, 0, 1, 1, "#0000ff"), delay: 0.1) }
        end
        assert_equal [1, 2, 3, 4], Flipbook.read(path).map { |frame| frame.bytes.unpack("N*").count(0x0000ffff) }
      end
    end
  end

  def test_apng_reader_shares_one_palette_among_all_frames
    colors = [[255, 0, 0, 255], [0, 0, 255, 128]]
    row = ->(*indices) { Zlib::Deflate.deflate(["\0", *indices.map(&:chr)].join.b) }
    control = ->(sequence) { [sequence, 2, 1, 0, 0, 1, 10, 0, 0].pack("N5n2C2") }
    png = [["IHDR", [2, 1, 8, 3, 0, 0, 0].pack("N2C5")], ["acTL", [2, 0].pack("N2")], ["PLTE", colors.flat_map { |color| color.first(3) }.pack("C*")], ["tRNS", colors.map(&:last).pack("C*")],
           ["fcTL", control.call(0)], ["IDAT", row.call(0, 1)], ["fcTL", control.call(1)], ["fdAT", [2].pack("N") + row.call(1, 0)], ["IEND", ""]]
    bytes = png.each_with_object(Tessel::SIGNATURE.dup) { |(type, data), output| Tessel::PNG::Chunk.write(output, type, data) }
    assert_equal [colors, colors.reverse], Flipbook::APNG::Reader.new(bytes).read.map { |frame| [frame[0, 0], frame[1, 0]] }
  end

  def test_apng_writer_checks_the_size_of_frames_and_closes_once
    io = StringIO.new("".b)
    writer = Flipbook::APNG::Writer.new(io, width: 2, height: 1, loop: 0xffff_ffff)
    [Tessel::Image.new(2, 2), Tessel::Image.new(1, 1)].each { |image| assert_raise(ArgumentError) { writer.add(image, delay: 1) } }
    2.times { writer.add(solid([255, 0, 0, 255]), delay: 1) }
    assert_same writer, writer.close.close
    chunks = png_chunks(io.string)
    assert_equal %w[IHDR acTL fcTL IDAT fcTL fdAT IEND], chunks.map(&:first)
    assert_equal [2, 0xffff_ffff], chunks[1][1].unpack("N2")
    # A frame without any change still needs one pixel, which is the first one.
    assert_equal [1, 1, 1, 0, 0], chunks[4][1].unpack("N5")
  end

  def test_written_files_keep_the_permissions_of_the_file_that_they_replace
    Dir.mktmpdir do |directory|
      path = File.join(directory, "a.gif")
      old = File.umask(0o027)
      Flipbook.write(path, [solid([255, 0, 0, 255])], fps: 10)
      assert_equal 0o640, File.stat(path).mode & 0o777
      File.umask(0)
      Flipbook.write(File.join(directory, "b.gif"), [solid([255, 0, 0, 255])], fps: 10)
      assert_equal 0o666, File.stat(File.join(directory, "b.gif")).mode & 0o777
      File.chmod(0o755, path)
      Flipbook.write(path, [solid([255, 0, 0, 255])], fps: 10)
      assert_equal 0o755, File.stat(path).mode & 0o777
    ensure
      File.umask(old)
    end
  end

  def test_apng_streaming_falls_back_for_non_seekable_io
    writer_io = Class.new do
      attr_reader :bytes

      def initialize
        @bytes = "".b
      end

      def write(value)
        @bytes << value
        value.bytesize
      end
    end.new
    image = solid([1, 2, 3, 255])
    writer = Flipbook::APNG::Writer.new(writer_io, width: 2, height: 1)
    writer.add(image, delay: Rational(1, 10))
    writer.close

    assert_equal Tessel::SIGNATURE, writer_io.bytes.byteslice(0, 8)
    assert_equal 1, png_chunks(writer_io.bytes).find { |type, _| type == "acTL" }.last.unpack1("N")

    # A pipe has the methods to move in it, but raises an error.
    reader, pipe = IO.pipe(binmode: true)
    writer = Flipbook::APNG::Writer.new(pipe, width: 2, height: 1)
    writer.add(image, delay: Rational(1, 10))
    writer.close
    pipe.close
    assert_equal writer_io.bytes, reader.read
  end

  def test_gif_marks_transparent_pixels
    first = solid([255, 0, 0, 255])
    second = first.dup
    second[0, 0] = [0, 0, 0, 0]

    Dir.mktmpdir do |directory|
      path = File.join(directory, "alpha.gif")
      Flipbook.write(path, [first, second], fps: 10)
      bytes = File.binread(path)

      controls = bytes.scan(/!\xF9\x04(.{4})\x00/mn).map(&:first)
      assert_equal 2, controls.length
      assert_equal 1, controls.last.getbyte(0) & 1
      apng_path = File.join(directory, "alpha.png")
      Flipbook.write(apng_path, [first], fps: 10)
      assert_equal first.bytes, Tessel.decode(File.binread(apng_path)).bytes
    end
  end

  def test_fading_turns_each_frame_into_the_next_one
    frames = [[0, 100, 200, 255], [40, 60, 210, 255]].map { |color| Tessel::Image.new(3, 2, fill: color) }
    animation = Flipbook::Animation.new(frames:, delays: [2, 1], loop: true)
    faded = animation.fade(0.3, fps: 10)

    assert_equal [[0, 100, 200], [10, 90, 203], [20, 80, 205], [30, 70, 208], [40, 60, 210], [30, 70, 208], [20, 80, 205], [10, 90, 203]], faded.frames.map { |frame| frame[2, 1].first(3) }
    assert_equal [2, *[Rational(1, 10)] * 3, 1, *[Rational(1, 10)] * 3], faded.delays
    assert_equal [2, true], [animation.length, faded.loop]
    animation.loop = false
    assert_equal [5, 3], [animation.fade(0.3, fps: 10).length, animation.fade(0.001).length]
    assert_equal 1, animation.slice(0..0).fade(1).length

    # The hidden color of a transparent pixel does not show.
    clear = Tessel::Image.new(3, 2, fill: [255, 255, 255, 0])
    middle = Flipbook::Animation.new(frames: [frames[0], clear], delays: [1, 1], loop: false).fade(0.1, fps: 10).frames[1]
    assert_equal [0, 100, 200, 128], middle[0, 0]
  end

  def test_fading_large_images_differs_from_a_loop_by_rounding_only
    random = Random.new(2)
    images = Array.new(2) { Tessel::Image.from_rgba(33, 21, Array.new(33 * 21) { random.bytes(3) + "\xFF".b }.join) }
    [0, 0.25, 0.7, 1].each do |amount|
      mixed = Flipbook::Mixer.between(*images, amount).bytes.unpack("C*")
      exact = images[0].bytes.unpack("C*").zip(images[1].bytes.unpack("C*")).map { |one, other| one + ((other - one) * amount) }
      assert_operator mixed.zip(exact).map { |value, right| (value - right).abs }.max, :<=, 1
    end
  end

  def test_animations_are_cut_reversed_and_written_with_their_timing
    colors = %w[#100000 #200000 #300000 #400000]
    animation = Flipbook::Animation.new(frames: colors.map { |color| Tessel::Image.new(2, 1, fill: color) }, delays: [1, 2, 3, 4].map { |tenths| Rational(tenths, 10) }, loop: 3)
    reds = ->(result) { result.frames.map { |frame| frame[0, 0][0] / 16 } }

    assert_equal 1, animation.duration
    assert_equal [[2, 3], [Rational(1, 5), Rational(3, 10)], 3], [reds.(animation.slice(1..2)), animation.slice(1..2).delays, animation.slice(1..2).loop]
    assert_equal [3, 4], reds.(animation.slice(-2..))
    assert_equal [[4, 3, 2, 1], [4, 3, 2, 1]], [reds.(animation.reverse), animation.reverse.delays.map { |delay| delay * 10 }]
    assert_equal [[1, 2, 3, 4], [1, 2, 3, 19], 3], [reds.(animation.hold(1.5)), animation.hold(1.5).delays.map { |delay| delay * 10 }, animation.hold(1.5).loop]
    [0, -1, Float::NAN, "2"].each { |seconds| assert_raise(ArgumentError) { animation.hold(seconds) } }
    [0, -1, Float::NAN, "2"].each { |seconds| assert_raise(ArgumentError) { animation.fade(seconds) } }
    assert_raise(ArgumentError) { animation.fade(1, fps: 0) }

    steady = Flipbook::Animation.new(frames: Array.new(30) { |red| Tessel::Image.new(1, 1, fill: [red, 0, 0, 255]) }, delays: [Rational(1, 30)] * 30, loop: true)
    numbers = ->(result) { result.frames.map { |frame| frame[0, 0][0] } }
    assert_equal [[0, 3, 6, 9, 12, 15, 18, 21, 24, 27], [Rational(1, 10)], true], [numbers.(steady.max_fps(10)), steady.max_fps(10).delays.uniq, steady.max_fps(10).loop]
    # 30 frames a second do not fit evenly into 20, but the delays stay even.
    assert_equal [[0, 1, 3, 4, 6, 7], [Rational(1, 20)], 1], [numbers.(steady.max_fps(20)).first(6), steady.max_fps(20).delays.uniq, steady.max_fps(20).duration]
    assert_equal steady, steady.max_fps(30)
    paused = Flipbook::Animation.new(frames: steady.frames.first(4), delays: [0.01, 0.01, 2, 0.01], loop: true)
    assert_equal [[0, 2], [Rational(1, 10), Rational(193, 100)]], [numbers.(paused.max_fps(10)), paused.max_fps(10).delays]
    # An animation that ends shows its last frame until the end.
    paused.loop = false
    assert_equal [0, 3], numbers.(paused.max_fps(10))
    [0, -1, Float::NAN, "2"].each { |rate| assert_raise(ArgumentError) { steady.max_fps(rate) } }
    assert_equal [1, 2, 3, 4], reds.(animation)
    assert_raise(ArgumentError) { animation.slice(4..8) }
    assert_raise(ArgumentError) { animation.slice(9..) }
    assert_raise(TypeError) { animation.slice(1) }

    Dir.mktmpdir do |directory|
      %w[a.gif a.png].each do |name|
        path = File.join(directory, name)
        assert_equal path, animation.reverse.write(path)
        saved = Flipbook.read_animation(path)
        assert_equal [[4, 3, 2, 1], animation.delays.reverse, 3], [reds.(saved), saved.delays, saved.loop]
      end
      once = animation.write(File.join(directory, "once.gif"), loop: false)
      assert_equal false, Flipbook.read_animation(once).loop
    end
  end

  def test_fading_weighs_translucent_colors_by_their_alpha
    random = Random.new(3)
    first, second = Array.new(2) { Tessel::Image.from_rgba(16, 16, Array.new(256) { [random.rand(256), random.rand(256), random.rand(256), [0, 255, random.rand(256)].sample(random:)] }.flatten.pack("C*")) }
    faded = Flipbook::Animation.new(frames: [first, second], delays: [1, 1], loop: false).fade(0.3, fps: 10).frames
    assert_equal 5, faded.length
    faded[1..3].each.with_index(1) do |image, step|
      256.times do |place|
        one, other = [first, second].map { |frame| frame[place % 16, place / 16] }
        weights = [one[3] * Rational(4 - step, 4), other[3] * Rational(step, 4)]
        color = weights.sum.zero? ? [0, 0, 0, 0] : [*(0..2).map { |channel| ((one[channel] * weights[0]) + (other[channel] * weights[1])) / weights.sum }, weights.sum].map(&:round)
        assert_equal color, image[place % 16, place / 16], "step #{step}, pixel #{place}"
      end
    end
  end

  def test_max_fps_shows_the_frame_of_each_moment
    random = Random.new(4)
    40.times do |round|
      rate = [Rational(3, 2), 10, Rational(7, 3), 25][round % 4]
      delays = Array.new(random.rand(1..9)) { Rational(random.rand(1..30), 100) / rate * 10 }
      frames = delays.each_index.map { |index| solid([index, 0, 0, 255]) }
      limited = Flipbook::Animation.new(frames:, delays:, loop: true).max_fps(rate)
      assert_equal delays.sum, limited.duration
      next assert_equal(delays, limited.delays) if delays.all? { |delay| delay * rate >= 1 }

      visible = lambda do |animation, time|
        ends = animation.delays.each_with_object([]) { |delay, sums| sums << (sums.last || 0) + delay }
        animation.frames[ends.index { |finish| finish > time }][0, 0][0]
      end
      original = Flipbook::Animation.new(frames:, delays:, loop: true)
      (0...(delays.sum * rate).ceil).each { |slot| assert_equal visible.call(original, slot / rate.to_r), visible.call(limited, slot / rate.to_r), "round #{round}, slot #{slot}" }
      assert_operator limited.delays[..-2].min || 1, :>=, 1 / rate.to_r
    end
    long = Flipbook::Animation.new(frames: [solid([1, 0, 0, 255])] * 2, delays: [0.15, 0.15], loop: true)
    assert_equal [0.15, 0.15], long.max_fps(10).delays
  end

  def test_speed_scales_delays_and_drops_frames_that_would_be_too_short
    frames = Array.new(6) { |index| Tessel::Image.new(1, 1, fill: [index, 0, 0, 255]) }
    animation = ->(delay, count = 6) { Flipbook::Animation.new(frames: frames.first(count), delays: [delay] * count, loop: true) }
    kept = ->(result) { [result.frames.map { |frame| frame[0, 0][0] }, result.delays] }

    assert_equal [[0, 1, 2, 3, 4, 5], [Rational(1, 20)] * 6], kept.(animation.(Rational(1, 10)).speed(2))
    assert_equal [[0, 1, 2, 3, 4, 5], [Rational(1, 5)] * 6], kept.(animation.(Rational(1, 10)).speed(0.5))
    assert_equal [[0, 2, 4], [Rational(1, 40)] * 3], kept.(animation.(Rational(1, 20)).speed(4))
    assert_equal [[0, 2], [Rational(1, 40), Rational(3, 80)]], kept.(animation.(Rational(1, 20), 5).speed(4))
    assert_equal [[0], [Rational(3, 500)]], kept.(animation.(Rational(1, 10)).speed(100))
    assert_equal [[0, 1, 2, 3, 4, 5], [Rational(1, 60)] * 6], kept.(animation.(Rational(1, 60)).speed(1))
    [0, -1, Float::NAN, Float::INFINITY, "2", nil].each { |factor| assert_raise(ArgumentError) { animation.(1).speed(factor) } }
  end

  def test_speed_is_exact_and_keeps_frames_of_a_fiftieth_of_a_second
    animation = ->(*delays) { Flipbook::Animation.new(frames: delays.each_index.map { |index| solid([index, 0, 0, 255]) }, delays:, loop: true) }
    assert_equal [Rational(1, 11), Rational(2, 11)], animation.call(0.1, 0.2).speed(1.1).delays
    assert_equal [Rational(1, 50)] * 3, animation.call(0.04, 0.04, 0.04).speed(2).delays
    assert_equal [Rational(4, 150)] * 2, animation.call(0.02, 0.02, 0.02, 0.02).speed(1.5).delays
    assert_equal [Rational(13, 200)], animation.call(0.1, 0.03).speed(2).delays
    assert_equal [Rational(1, 100)] * 2, animation.call(0.005, 0.005).speed(0.5).delays
    ["20", 0, -1, Float::INFINITY, Float::NAN, Complex(1, 1)].each do |fps|
      assert_equal "the frame rate must be a positive number", assert_raise(ArgumentError) { animation.call(1, 1).fade(1, fps:) }.message
    end
  end

  def test_resize_keeps_at_least_one_pixel_and_refuses_frames_of_other_sizes
    animation = ->(*sizes) { Flipbook::Animation.new(frames: sizes.map { |size| Tessel::Image.new(*size, fill: "red") }, delays: sizes.map { 1 }, loop: true) }
    [[{ width: 10 }, [1000, 3], [10, 1]], [{ height: 10 }, [3, 1000], [1, 10]]].each do |side, size, expected|
      assert_equal expected, animation.call(size).resize(**side).frames.first.then { |frame| [frame.width, frame.height] }
    end
    [[4, 5], [5, 4]].each { |other| assert_equal "frame dimensions must match", assert_raise(ArgumentError) { animation.call([4, 4], other).resize(width: 2) }.message }
    Dir.mktmpdir do |directory|
      paths = [[40, 40], [1000, 3]].each_with_index.map { |size, index| Tessel::Image.new(*size, fill: "red").write(File.join(directory, "#{index}.png")) && File.join(directory, "#{index}.png") }
      padded = Flipbook.read_images(paths, fps: 1, pad: "white").frames.last
      assert_equal 40, 40.times.sum { |y| 40.times.count { |x| padded[x, y] == [255, 0, 0, 255] } }
    end
  end

  def test_resize_keeps_hard_edges_where_at_least_half_of_a_pixel_is_covered
    half = lambda do |opaque, width|
      image = Tessel::Image.new(width, 1).fill_rect(0, 0, opaque, 1, [9, 8, 7, 255])
      Flipbook::Animation.new(frames: [image], delays: [1], loop: true).resize(width: 1).frames.first[0, 0]
    end
    assert_equal [9, 8, 7, 255], half.call(1, 2)
    assert_equal [0, 0, 0, 0], half.call(128, 257)
    assert_equal [9, 8, 7, 255], half.call(3, 5)
    assert_equal [9, 8, 7, 255], half.call(129, 257)
  end

  def test_photos_read_at_a_part_of_their_size_stay_as_sharp
    random = Random.new(5)
    photo = Tessel::Image.new(32, 24)
    768.times { |index| photo[index % 32, index / 32] = [random.rand(256)] * 3 + [255] }
    photo = Flipbook::Animation.new(frames: [photo], delays: [1], loop: true).resize(width: 256, height: 192).frames.first
    Dir.mktmpdir do |directory|
      path = File.join(directory, "a.jpg")
      photo.write(path, quality: 95)
      small = Flipbook.read_images([path], fps: 1, width: 32).frames.first
      exact = Flipbook::Animation.new(frames: [Tessel.read(path)], delays: [1], loop: true).resize(width: 32).frames.first
      assert_operator channel_differences(small, exact).max, :<=, 3
    end
  end

  def test_resize_averages_the_area_of_each_new_pixel
    resize = lambda do |width, *pixels, **size|
      image = Tessel::Image.from_rgba(width, pixels.length / width, pixels.flatten.pack("C*"))
      result = Flipbook::Animation.new(frames: [image], delays: [1], loop: true).resize(**size).frames.first
      [result.width, result.height, result.bytes.unpack("C*").each_slice(4).to_a]
    end
    gray = ->(value, alpha = 255) { [value, value, value, alpha] }

    assert_equal [2, 1, [gray.(30), gray.(190)]], resize.(3, gray.(0), gray.(90), gray.(240), width: 2, height: 1)
    assert_equal [1, 1, [gray.(25)]], resize.(2, gray.(10), gray.(20), gray.(30), gray.(40), width: 1)
    assert_equal [1, 1, [gray.(25)]], resize.(2, gray.(10), gray.(20), gray.(30), gray.(40), height: 1)
    # A transparent pixel adds no color, and its edge stays hard unless the source has soft alpha.
    assert_equal [1, 1, [[200, 0, 0, 255]]], resize.(2, [200, 0, 0, 255], [0, 255, 0, 0], width: 1)
    assert_equal [1, 1, [[0, 0, 0, 0]]], resize.(3, [200, 0, 0, 255], gray.(9, 0), gray.(9, 0), width: 1)
    assert_equal [2, 1, [[200, 0, 0, 128], gray.(9, 100)]], resize.(4, [200, 0, 0, 255], [0, 255, 0, 0], gray.(9, 100), gray.(9, 100), width: 2, height: 1)
    [{}, { width: 0 }, { height: -1 }].each { |size| assert_raise(ArgumentError) { resize.(1, gray.(1), **size) } }
  end

  def test_resize_treats_every_frame_alone_and_enlarges_pixel_art_exactly
    random = Random.new(5)
    frames = [Tessel::Image.from_rgba(9, 7, random.bytes(9 * 7 * 4))]
    3.times { frames << frames.last.dup.fill_rect(random.rand(9), random.rand(7), 2, 2, random.bytes(4).bytes) }
    frames << frames.first
    animation = ->(images) { Flipbook::Animation.new(frames: images, delays: [1] * images.length, loop: true) }

    single = frames.map { |frame| animation.([frame]).resize(width: 4, height: 5).frames.first.bytes }
    assert_equal single, animation.(frames).resize(width: 4, height: 5).frames.map(&:bytes)
    opaque = frames.map { |frame| Tessel::Image.from_rgba(9, 7, frame.bytes.unpack("a3x" * 63).join("\xFF".b) << 255) }
    assert_equal opaque.map { |frame| frame.scale_nearest(27, 21).bytes }, animation.(opaque).resize(width: 27).frames.map(&:bytes)
  end

  def test_frames_are_read_one_at_a_time_without_the_rest_of_the_file
    Dir.mktmpdir do |directory|
      frames = Array.new(4) { |index| Tessel::Image.new(4, 2, fill: [index * 20, 0, 0, 255]) }
      %w[gif png].each do |extension|
        path = File.join(directory, "input.#{extension}")
        Flipbook.write(path, frames, delay: 0.2)

        read = []
        assert_nil Flipbook.each_frame(path) { |frame| read << frame.bytes }
        assert_equal frames.map(&:bytes), read
        assert_equal frames.map(&:bytes), Flipbook.each_frame(path).map(&:bytes)
        copy = File.join(directory, "copy.#{extension}")
        Flipbook.write(copy, Flipbook.each_frame(path), delay: 0.2)
        assert_equal frames.map(&:bytes), Flipbook.read(copy).map(&:bytes)
        assert_match(/max_total_pixels/, assert_raise(Flipbook::Error) { Flipbook.each_frame(path, max_total_pixels: 24).to_a }.message)
      end

      gif = File.join(directory, "input.gif")
      File.binwrite(gif, File.binread(gif).byteslice(0..-20))
      assert_equal frames.first.bytes, Flipbook.each_frame(gif, max_total_pixels: 8).first.bytes
      assert_raise(Flipbook::Error) { Flipbook.each_frame(gif).to_a }
    end
  end

  def test_resize_of_small_changes_gives_the_same_as_each_frame_alone
    random = Random.new(1)
    image = Tessel::Image.new(40, 23, fill: "#336699")
    frames = Array.new(40) do
      width, height = random.rand(1..12), random.rand(1..6)
      image = image.dup.fill_rect(random.rand(41 - width), random.rand(24 - height), width, height, [random.rand(256), random.rand(256), 0, 255])
    end
    [{ width: 17 }, { width: 40, height: 9 }, { width: 61 }, { width: 1 }].each do |size|
      together = Flipbook::Animation.new(frames:, delays: [0.1] * 40, loop: true).resize(**size).frames
      alone = frames.map { |frame| Flipbook::Animation.new(frames: [frame], delays: [0.1], loop: true).resize(**size).frames.first }
      assert_equal alone.map(&:bytes), together.map(&:bytes)
    end
  end

  def test_frames_are_resized_while_they_are_read
    Dir.mktmpdir do |directory|
      random = Random.new(8)
      [[255], [0, 255], [0, 90, 255]].each do |alphas|
        frames = Array.new(3) { Tessel::Image.from_rgba(6, 4, Array.new(24) { random.bytes(3).bytes << alphas.sample(random:) }.flatten.pack("C*")) }
        paths = frames.each_with_index.map { |frame, index| File.join(directory, "#{index}.png").tap { |path| frame.write(path) } }
        animation = File.join(directory, "animation.png")
        Flipbook.write(animation, frames, fps: 5)

        expected = Flipbook::Animation.new(frames:, delays: [1] * 3, loop: true).resize(width: 3).frames.map(&:bytes)
        assert_equal expected, Flipbook.read_images(paths, fps: 5, width: 3).frames.map(&:bytes)
        resized = Flipbook.read_animation(animation, height: 2)
        assert_equal [expected, [Rational(1, 5)] * 3], [resized.frames.map(&:bytes), resized.delays]
      end
      assert_raise(ArgumentError) { Flipbook.read_animation(File.join(directory, "animation.png"), width: 0) }
    end
  end

  def test_photos_are_read_upright_and_at_a_part_of_their_size
    omit "needs Tessel 0.5" unless defined?(Tessel::JPEG)

    Dir.mktmpdir do |directory|
      photo = Tessel::Image.new(403, 202, fill: "#3366cc").fill_rect(0, 0, 200, 202, "#cc6633")
      exif = "Exif\0\0MM\0*".b + [8, 1, 0x112, 3, 1, 6, 0].pack("NnnnNnn")
      upright, turned = %w[upright.jpg turned.jpg].map { |name| File.join(directory, name) }
      File.binwrite(upright, Tessel::JPEG.encode(photo))
      File.binwrite(turned, Tessel::JPEG.encode(photo.rotate(270)).sub("\xFF\xD8".b) { "\xFF\xD8\xFF\xE1".b + [exif.bytesize + 2].pack("n") + exif })

      [[{}, [403, 202]], [{ width: 40 }, [40, 20]], [{ height: 10 }, [20, 10]], [{ width: 7, height: 30 }, [7, 30]]].each do |size, expected|
        frames = Flipbook.read_images([upright, turned], fps: 4, **size).frames
        assert_equal [expected] * 2, frames.map { |frame| [frame.width, frame.height] }
        frames.each { |frame| assert_operator frame[0, 0][0], :>, frame[frame.width - 1, 0][0] + 100 }
      end
    end
  end

  def test_apng_frames_hold_exactly_the_pixels_that_changed
    random = Random.new(4)
    frames = [Tessel::Image.from_rgba(13, 9, Array.new(117) { random.bytes(3) + "\xFF".b }.join)]
    40.times do |index|
      frames << frames.last.dup
      random.rand(4).times { frames.last[random.rand(13), random.rand(9)] = [*random.bytes(3).bytes, index % 5 == 4 ? 90 : 255] }
    end
    Dir.mktmpdir do |directory|
      path = File.join(directory, "changes.png")
      Flipbook.write(path, frames, fps: 10)
      chunks = png_chunks(File.binread(path))
      controls = chunks.filter_map { |type, data| data.unpack("x4N4x4C2") if type == "fcTL" }.drop(1)
      parts = chunks.filter_map { |type, data| data.byteslice(4..) if type == "fdAT" }

      frames.each_cons(2).zip(controls, parts) do |(before, after), (width, height, left, top, disposal, blend), data|
        changed = (0...9).to_a.product((0...13).to_a).select { |y, x| before[x, y] != after[x, y] }
        rows, columns = changed.empty? ? [[0, 0], [0, 0]] : changed.transpose.map(&:minmax)
        assert_equal [columns[0], rows[0], columns[1] - columns[0] + 1, rows[1] - rows[0] + 1], [left, top, width, height]
        area = (top...(top + height)).to_a.product((left...(left + width)).to_a)
        opaque = area.all? { |y, x| after[x, y][3] == 255 }
        assert_equal [0, opaque ? 1 : 0], [disposal, blend]
        colors = area.map { |y, x| opaque && !changed.include?([y, x]) ? [0, 0, 0, 0] : after[x, y] }
        png = Tessel::SIGNATURE.dup
        [["IHDR", [width, height, 8, 6, 0, 0, 0].pack("N2C5")], ["IDAT", data], ["IEND", ""]].each { |type, body| Tessel::PNG::Chunk.write(png, type, body) }
        assert_equal colors.flatten, Tessel.decode(png).bytes.bytes
      end
      assert_equal frames.map(&:bytes), Flipbook.read(path).map(&:bytes)
    end
  end

  def test_fuzz_compares_each_channel_with_the_last_written_color
    random = Random.new(6)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "fuzz.png")
      [1, 7, 200, 254].each do |fuzz|
        frames = [Array.new(45) { [*Array.new(3) { [0, 255, random.rand(256)].sample(random:) }, 255] }]
        5.times do
          frames << frames.last.map do |*color, alpha|
            [*color.map { |channel| (channel + ([0, 0, fuzz - 1, fuzz, fuzz, fuzz + 1].sample(random:) * [1, -1].sample(random:))).clamp(0, 255) }, [alpha, alpha, alpha, 254].sample(random:)]
          end
        end
        written = frames.drop(1).each_with_object([frames.first]) do |frame, result|
          result << frame.zip(result.last).map { |now, before| now[3] == before[3] && now.zip(before).all? { |one, other| (one - other).abs <= fuzz } ? before : now }
        end
        Flipbook.write(path, frames.map { |frame| Tessel::Image.from_rgba(9, 5, frame.flatten.pack("C*")) }, fps: 10, fuzz:)
        assert_equal written, Flipbook.read(path).map { |frame| frame.bytes.bytes.each_slice(4).to_a }
      end
    end
  end

  def test_resize_agrees_with_exact_fractions
    random = Random.new(7)
    # The share of each source pixel that lies under a target pixel.
    shares = lambda do |source, target|
      Array.new(target) { |index| (0...source).to_h { |place| [place, [Rational((index + 1) * source, target), place + 1].min - [Rational(index * source, target), place].max] }.select { |_, share| share.positive? } }
    end
    [[0, 0, 255], [0, 1, 80, 200, 255]].each do |alphas|
      image = Tessel::Image.from_rgba(13, 7, Array.new(91) { [*random.bytes(3).bytes, alphas.sample(random:)] }.flatten.pack("C*"))
      [[5, 3], [4, 11], [20, 9], [13, 2], [1, 1]].each do |width, height|
        expected = shares.(7, height).product(shares.(13, width)).map do |rows, columns|
          parts = rows.to_a.product(columns.to_a).map { |(y, down), (x, across)| [image[x, y], down * across] }
          weight = parts.sum { |pixel, share| pixel[3] * share }
          alpha = ((weight * width * height / 91) + 1/2r).floor
          alpha = alpha < 128 ? 0 : 255 if alphas.length == 3
          next [0, 0, 0, 0] if alpha.zero?

          [*Array.new(3) { |channel| ((parts.sum { |pixel, share| pixel[channel] * pixel[3] * share } / weight) + 1/2r).floor }, alpha]
        end
        resized = Flipbook::Animation.new(frames: [image], delays: [1], loop: true).resize(width:, height:).frames.first
        assert_equal expected, resized.bytes.bytes.each_slice(4).to_a, "#{width}x#{height}"
      end
    end
  end

  def test_gif_reader_reads_interlaced_frames_with_their_own_colors
    random = Random.new(8)
    # Extensions with a comment and with plain text, which are no part of the picture.
    extensions = "!\xFE\x03abc\0!\x01\x0C".b + ("\1" * 12) + "\x02hi\0"
    [1, 2, 3, 5, 8, 9, 17, 18].each do |height|
      colors = Array.new(8) { random.bytes(3).bytes }
      rows = Array.new(height) { Array.new(3) { random.rand(8) } }
      order = [[0, 8], [4, 8], [2, 4], [1, 2]].flat_map { |start, step| start.step(height - 1, step).to_a }
      [[0x40, order], [0, rows.each_index.to_a]].each do |flag, places|
        data = Flipbook::GIF::LZW.encode(rows.values_at(*places).flatten.pack("C*"), 3)
        gif = "GIF87a".b + [5, height + 3, 0, 0, 0].pack("v2C3") + extensions + "," + [1, 2, 3, height, 0x80 | flag | 2].pack("v4C") + colors.flatten.pack("C*") + "\x03" + data + ";"
        frame, = Flipbook::GIF::Reader.new(gif).read

        expected = Tessel::Image.new(5, height + 3)
        rows.each_with_index { |row, y| row.each_with_index { |index, x| expected[x + 1, y + 2] = [*colors[index], 255] } }
        assert_equal [5, height + 3, expected.bytes], [frame.width, frame.height, frame.bytes]
      end
    end
  end

  def test_info_describes_recordings_that_are_too_long_to_read
    frame = [0, 0, 0, 0, [[255, 0, 0, 255]]]
    gif = "GIF89a".b + [1000, 1001, 0x80, 0, 0].pack("v2C3") + ("\0" * 6) + ((",".b + [0, 0, 1, 1, 0].pack("v4C") + "\x02" + Flipbook::GIF::LZW.encode("\0", 2)) * 101) + ";"
    Dir.mktmpdir do |directory|
      { "long.png" => apng(1000, 1001, [frame] * 101), "long.gif" => gif }.each do |name, bytes|
        path = File.join(directory, name)
        File.binwrite(path, bytes)
        assert_equal({ width: 1000, height: 1001, frames: 101 }, Flipbook.info(path).slice(:width, :height, :frames))
      end
      assert_match(/max_total_pixels/, assert_raise(Flipbook::Error) { Flipbook.read(File.join(directory, "long.png")) }.message)
    end
  end

  def test_gifs_have_at_most_the_number_of_colors_asked_for
    image = Tessel::Image.from_rgba(32, 32, Array.new(1024) { |index| [index % 256, index / 4, 90, 255] }.flatten.pack("C*"))
    clear = image.dup.fill_rect(0, 0, 4, 4, [0, 0, 0, 0], blend: :copy)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "colors.gif")
      # Each case has the number of opaque colors that can remain, as one entry stands for unchanged or clear pixels.
      [[[image], 4, 4], [[image, image.dup.fill_rect(0, 0, 9, 9, "#ffffff")], 4, 4], [[clear], 4, 3], [[image], 256, 256], [[image, clear], 256, 255], [[clear], 2, 1]].each do |frames, colors, most|
        { global: frames, per_frame: frames.each }.each do |palette, source|
          Flipbook.write(path, source, fps: 10, colors:, palette:)
          written = Flipbook.read(path)
          written = written.first(1) if palette == :per_frame
          counts = written.map { |frame| frame.bytes.unpack("N*").uniq.count { |pixel| pixel != 0 } }
          limit = palette == :global ? most : [colors - 1, 1].max
          assert_operator counts.max, :<=, limit
          assert_operator counts.max, :>=, limit / 2.0
        end
      end
    end
  end

  def test_delays_become_the_closest_fractions_of_an_apng
    { Rational(1, 30) => [1, 30], 65_535 => [65_535, 1], Rational(1, 100_000) => [1, 65_535], Rational(1, 1_000_000) => [1, 65_535],
      Rational(12_345, 100_003) => [8090, 65_535], 1.5000001 => [65_534, 43_689], 65_534.7 => [65_535, 1], Rational(65_535, 65_536) => [65_534, 65_535] }.each do |delay, fraction|
      io = StringIO.new("".b)
      writer = Flipbook::APNG::Writer.new(io, width: 2, height: 1)
      writer.add(solid([255, 0, 0, 255]), delay:)
      writer.close
      assert_equal fraction, png_chunks(io.string).to_h.fetch("fcTL").unpack("x20n2"), delay.inspect
    end
  end

  def test_centiseconds_carry_the_remainder_to_the_next_frame
    assert_equal [3, 3, 4, 3], Flipbook::Timing.centiseconds([Rational(1, 30)] * 4)
    assert_equal [0, 1, 0, 1, 25], Flipbook::Timing.centiseconds([0.005, 0.005, 0.005, 0.005, 0.25])
    assert_equal [1000, 12_345], Flipbook::Timing.centiseconds([10, 123.45])
  end

  def test_only_gifs_faster_than_viewers_play_them_give_a_warning
    warnings = lambda do |name, **options|
      Dir.mktmpdir do |directory|
        messages = []
        Flipbook::Timing.define_singleton_method(:warn) { |message| messages << message }
        Flipbook.write(File.join(directory, name), [solid([255, 0, 0, 255])], **options)
        messages
      ensure
        Flipbook::Timing.singleton_class.remove_method(:warn)
      end
    end
    assert_equal ["Flipbook: delays below 1/50 second may be clamped by GIF viewers"], warnings.call("a.gif", fps: 51)
    assert_empty warnings.call("a.gif", fps: 50)
    assert_empty warnings.call("a.png", fps: 51)
  end

  def test_write_explains_wrong_arguments
    Dir.mktmpdir do |directory|
      image = solid([255, 0, 0, 255])
      clear = solid([0, 0, 0, 0])
      colors = Array.new(256) { |index| [index, 0, 0] }
      {
        ["a.webp", [image], {}] => "output path must end in .gif, .png, or .apng",
        ["a.gif", [], {}] => "at least one frame is required",
        ["a.gif", [image, Tessel::Image.new(2, 2)], {}] => "frame dimensions must match",
        ["a.gif", [image, Tessel::Image.new(3, 1)], {}] => "frame dimensions must match",
        ["a.gif", [clear], { palette: colors }] => "palette needs one free entry for transparency",
        ["a.gif", [image], { palette: :best }] => "palette must be :global, :per_frame, or an RGB array",
        ["a.gif", [image].each, { palette: :best }] => "palette must be :global, :per_frame, or an RGB array",
        ["a.gif", [image], { palette: [] }] => "palette must contain 1 to 256 colors",
        ["a.gif", [image], { colors: 257 }] => "colors must be between 2 and 256",
        ["a.gif", [image], { colors: 2.5 }] => "colors must be between 2 and 256",
        ["a.gif", [image], { dither: :wavy }] => "unknown dither: wavy; use none, ordered, or floyd_steinberg",
        ["a.gif", [image], { loop: -1 }] => "loop must be true, false, or an integer from 0 to 65535",
        ["a.gif", [image], { loop: 65_536 }] => "loop must be true, false, or an integer from 0 to 65535",
        ["a.png", [image], { loop: 1 << 32 }] => "loop must be true, false, or an integer from 0 to 4294967295",
        ["a.gif", [image], { fps: nil, delay: 655.36 }] => "GIF frame delays cannot exceed 655.35 seconds",
        ["a.png", [image], { fps: nil, delay: 65_535.1 }] => "APNG frame delay cannot exceed 65535 seconds",
        ["a.gif", [image], { fps: nil }] => "fps or delay is required",
        ["a.gif", [image], { delay: 1 }] => "provide fps or delay, not both",
        ["a.gif", [image], { fps: nil, delay: 0 }] => "delay must be positive"
      }.each do |(path, frames, options), message|
        assert_equal message, assert_raise(ArgumentError) { Flipbook.write(File.join(directory, path), frames, fps: 10, **options) }.message
      end
      [[256, 0, 0], [0, -1, 0], [0, 0], [0, 0, 0, 0], [0.5, 0, 0], 7].each do |color|
        assert_equal "palette colors must be RGB triples", assert_raise(TypeError) { Flipbook.write(File.join(directory, "a.gif"), [image], fps: 10, palette: [color]) }.message
      end
      %w[a.gif a.png].each { |path| assert_raise(TypeError) { Flipbook.write(File.join(directory, path), [image], fps: 10, optimize: 1) } }
      assert_raise(TypeError) { Flipbook.write(File.join(directory, "a.gif"), [image], fps: "10") }
      assert_empty Dir.children(directory)
    end
  end

  def test_writers_explain_wrong_arguments
    image = solid([255, 0, 0, 255])
    new_writer = ->(kind, **options) { kind.new(StringIO.new("".b), **{ width: 2, height: 1, **options }) }
    [[Flipbook::GIF::Writer, 65_535], [Flipbook::APNG::Writer, 2_147_483_647]].each do |kind, largest|
      [{ width: 0 }, { height: 0 }, { width: largest + 1 }, { height: largest + 1 }].each do |size|
        assert_match(/between 1 and #{largest}/, assert_raise(ArgumentError) { new_writer.(kind, **size) }.message)
      end
      assert_nothing_raised { [1, largest].each { |side| new_writer.(kind, width: side, height: side, loop: 65_535) } }

      writer = new_writer.(kind)
      assert_match(/no frames/, assert_raise(Flipbook::Error) { writer.close }.message)
      assert_same writer, writer.add(image, delay: 1)
      assert_raise(TypeError) { writer.add(:image, delay: 1) }
      [[3, 1], [2, 2]].each { |size| assert_raise(ArgumentError) { writer.add(Tessel::Image.new(*size), delay: 1) } }
      writer.close
      assert_nothing_raised { writer.close }
      assert_raise(IOError) { writer.add(image, delay: 1) }
    end
    red = [[255, 0, 0]]
    { { colors: 257 } => "colors must be between 2 and 256", { dither: :wavy } => "unknown dither: wavy; use none, ordered, or floyd_steinberg", { transparent_index: 0 } => "transparent_index is only valid with a global palette", { palette: red * 3, transparent_index: 1 } => "transparent_index must be the last palette entry",
      { palette: red, transparent_index: 0 } => "global palette must include opaque and transparent colors" }.each do |options, message|
      assert_equal message, assert_raise(ArgumentError) { new_writer.(Flipbook::GIF::Writer, **options) }.message
    end
    assert_raise(TypeError) { new_writer.(Flipbook::GIF::Writer, palette: "red") }
    assert_nothing_raised { new_writer.(Flipbook::GIF::Writer, palette: [[0, 0, 255]] * 256) }
    assert_equal "palette must contain 1 to 256 colors", assert_raise(ArgumentError) { new_writer.(Flipbook::GIF::Writer, palette: red * 257) }.message
    [[256, 0, 0], [0, 0, -1], [0.5, 0, 0]].each { |color| assert_raise(TypeError) { new_writer.(Flipbook::GIF::Writer, palette: [color]) } }
  end

  def test_command_edits_and_describes_animations
    Dir.mktmpdir do |directory|
      input = File.join(directory, "input.gif")
      output = File.join(directory, "output.png")
      frames = Array.new(5) { |index| Tessel::Image.new(4, 2, fill: [index * 20, 0, 0, 255]) }
      Flipbook.write(input, frames, delay: 0.2)

      assert_equal ["#{output}\n", "", 0], run_command(input, "--fade", "0.2", "--no-loop", "-o", output, "--force")
      frames = Flipbook.read(input).length
      assert_equal frames + ((frames - 1) * 4), Flipbook.read(output).length
      File.delete(output)
      assert_equal ["#{output}\n", "", 0], run_command(input, "--frames", "1..", "--speed", "2", "--reverse", "--hold", "0.5", "--width", "2", "--loop", "2", "-o", output)
      edited = Flipbook.read_animation(output)
      assert_equal [80, 60, 40, 20], edited.frames.map { |frame| frame[0, 0][0] }
      assert_equal [[2, 1], [Rational(1, 10)] * 3 + [Rational(3, 5)], 2], [[edited.frames[0].width, edited.frames[0].height], edited.delays, edited.loop]
      assert_equal ["size: 4x2\nframes: 5\nduration: 1.0 s\nloop: forever\n", "", 0], run_command("info", input)
      assert_equal ["#{input}\n  size: 4x2\n  frames: 5\n  duration: 1.0 s\n  loop: forever\n" * 2, "", 0], run_command("info", input, input)

      _, message, status = run_command(input, "-o", output)
      assert_equal [true, 1], [message.include?("--force"), status]
      _, message, status = run_command(input, "--max-total-pixels", "39", "-o", output, "--force")
      assert_equal [true, 1], [message.include?("--max-total-pixels"), status]
      assert_equal 0, run_command("info", input, "--max-total-pixels", "40").last
      assert_equal 0, run_command(input, "--fuzz", "255", "-o", output, "--force").last
      assert_equal [0] * 5, Flipbook.read(output).map { |frame| frame[0, 0][0] }
      assert_equal 0, run_command(input, "--no-loop", "--jobs", "2", "-o", output, "--force").last
      assert_equal [5, false], Flipbook.read_animation(output).then { |animation| [animation.frames.length, animation.loop] }
      { ["info", __FILE__] => 1, [input, "--frames", "7..", "-o", "x.gif"] => 1, [input, "--frames", "1-2", "-o", "x.gif"] => 2, [input] => 2, [] => 2 }.each do |arguments, expected|
        out, message, status = run_command(*arguments)
        assert_equal ["", expected], [out, status], arguments.inspect
        assert message.start_with?("flipbook: "), message
      end
    end
  end

  def test_resize_notices_a_change_of_any_byte
    random = Random.new(12)
    [[12, 6], [12, 5], [9, 20], [14, 4]].each do |width, target|
      pixels = random.bytes(width * 2 * 4)
      before = Tessel::Image.from_rgba(width, 2, pixels)
      pixels.bytesize.times do |index|
        after = Tessel::Image.from_rgba(width, 2, pixels.dup.tap { |bytes| bytes.setbyte(index, bytes.getbyte(index) ^ 255) })
        scaler, other = Array.new(2) { Flipbook::Scaler.new(width: target, height: 1) }
        scaler.scale(before)
        assert_equal other.scale(after).bytes, scaler.scale(after).bytes, "#{width} to #{target}, byte #{index}"
      end
    end
  end

  def test_photos_keep_their_shape_in_any_orientation
    omit "needs Tessel 0.5" unless defined?(Tessel::JPEG)

    Dir.mktmpdir do |directory|
      path = File.join(directory, "a.jpg")
      size = ->(**options) { Flipbook.read_images([path], fps: 1, **options).frames.first.then { |frame| [frame.width, frame.height] } }
      jpeg = Tessel::JPEG.encode(Tessel::Image.new(403, 202, fill: "#3366cc"))
      (1..8).each do |orientation|
        exif = "Exif\0\0MM\0*".b + [8, 1, 0x112, 3, 1, orientation, 0].pack("NnnnNnn")
        File.binwrite(path, jpeg.sub("\xFF\xD8".b) { "\xFF\xD8\xFF\xE1".b + [exif.bytesize + 2].pack("n") + exif })
        assert_equal orientation > 4 ? [[202, 403], [40, 80]] : [[403, 202], [40, 20]], [size.(), size.(width: 40)], orientation.to_s
      end
      # Half of nine rows are five, which is more than half of the height.
      Tessel::Image.new(1000, 9, fill: "#3366cc").write(path)
      assert_equal [150, 1], size.(width: 150)
    end
  end

  def test_photos_are_read_at_least_twice_as_large_as_their_frames
    scaler = ->(**sides) { Flipbook::Scaler.new(**sides) }
    # A photo can lie on its side, and then it is as wide as this one is high.
    assert_equal [1066, 800], scaler.(width: 400).min_size([4000, 3000])
    assert_equal [800, 600], scaler.(width: 400, height: 300, fit: true).min_size([4000, 3000])
  end

  def test_reading_images_explains_wrong_arguments_and_warns_about_nothing
    Dir.mktmpdir do |directory|
      path = File.join(directory, "a.png")
      Tessel::Image.new(4, 2, fill: "#ff0000").write(path)
      {
        -> { Flipbook.read(__FILE__) } => [Flipbook::Error, "#{__FILE__}: not a GIF or APNG file"],
        -> { Flipbook.read_images(path, fps: 1) } => [TypeError, "paths must be an array"],
        -> { Flipbook.read_images([], fps: 1) } => [ArgumentError, "at least one image is required"],
        -> { Flipbook.read_sheet(path, columns: 0, fps: 1) } => [ArgumentError, "columns and rows must be positive integers"],
        -> { Flipbook.read_sheet(path, columns: 2.0, fps: 1) } => [ArgumentError, "columns and rows must be positive integers"],
        -> { Flipbook.read_sheet(path, columns: 2, rows: -1, fps: 1) } => [ArgumentError, "columns and rows must be positive integers"],
        -> { Flipbook.write(File.join(directory, "b.gif"), [1].each, fps: 1) } => [TypeError, "frames must be Tessel::Image values"]
      }.each do |action, (error, message)|
        assert_equal message, assert_raise(error, message, &action).message
      end
      messages = []
      Flipbook::Timing.define_singleton_method(:warn) { |message| messages << message }
      assert_equal [true] * 3, [Flipbook.read_images([path], fps: 100), Flipbook.read_images([path], fps: 100, pad: "#000000"), Flipbook.read_sheet(path, columns: 2, fps: 100)].map(&:loop)
      Flipbook.write(File.join(directory, "b.png"), [Tessel.read(path)].each, fps: 100)
      assert_empty messages
    ensure
      Flipbook::Timing.singleton_class.remove_method(:warn)
    end
  end

  def test_images_become_an_animation_in_the_order_given
    Dir.mktmpdir do |directory|
      paths = [30, 10, 20].map { |red| File.join(directory, "#{red}.png").tap { |path| Tessel::Image.new(4, 2, fill: [red, 0, 0, 255]).write(path) } }
      output = File.join(directory, "output.gif")

      animation = Flipbook.read_images(paths, delay: [0.1, 0.1, 1])
      assert_equal [30, 10, 20], animation.frames.map { |frame| frame[0, 0][0] }
      assert_equal [Rational(6, 5), true], [animation.duration, animation.loop]

      assert_equal ["#{output}\n", "", 0], run_command(*paths, "--fps", "4", "--width", "2", "-o", output)
      written = Flipbook.read_animation(output)
      assert_equal [[30, 10, 20], 2, [Rational(1, 4)] * 3], [written.frames.map { |frame| frame[0, 0][0] }, written.frames.first.width, written.delays]
      assert_equal ["flipbook: images need --fps or --delay", 2], run_command(*paths, "-o", output).then { |_, message, status| [message.lines.first.chomp, status] }

      small = File.join(directory, "small.png")
      Tessel::Image.new(1, 1).write(small)
      error = assert_raise(ArgumentError) { Flipbook.read_images([paths.first, small], fps: 4) }
      assert_equal "images must have the same size unless they are padded: #{small} is 1x1, but #{paths.first} is 4x2", error.message
      error = assert_raise(Flipbook::Error) { Flipbook.read_images([__FILE__], fps: 4) }
      assert_equal "#{__FILE__}: unknown image format", error.message
      assert_raise(ArgumentError) { Flipbook.read_images([], fps: 4) }
    end
  end

  test "padding puts images of different sizes in frames of one size" do
    Dir.mktmpdir do |directory|
      sizes = { "wide" => [8, 4], "high" => [4, 8], "large" => [16, 8], "small" => [2, 2] }
      paths = sizes.map do |name, (width, height)|
        File.join(directory, "#{name}.png").tap { |path| Tessel::Image.new(width, height, fill: "#ff0000").write(path) }
      end
      # The place and the size of the red area in each frame.
      areas = lambda do |frames|
        frames.map do |frame|
          red = (0...frame.height).to_a.product((0...frame.width).to_a).select { |y, x| frame[x, y] == [255, 0, 0, 255] }
          columns, rows = red.map(&:last).minmax, red.map(&:first).minmax
          [columns[0], rows[0], columns[1] - columns[0] + 1, rows[1] - rows[0] + 1]
        end
      end

      frames = Flipbook.read_images(paths, fps: 4, pad: "#0000ff").frames
      assert_equal [[8, 4]], frames.map { |frame| [frame.width, frame.height] }.uniq
      assert_equal [[0, 0, 8, 4], [3, 0, 2, 4], [0, 0, 8, 4], [3, 1, 2, 2]], areas.call(frames)
      assert_equal [0, 0, 255, 255], frames[1][0, 0]

      square = Flipbook.read_images(paths, fps: 4, width: 8, height: 8, pad: "#00000000").frames
      assert_equal [[0, 2, 8, 4], [2, 0, 4, 8], [0, 2, 8, 4], [3, 3, 2, 2]], areas.call(square)
      assert_equal [[0, 0, 4, 2], [1, 0, 1, 2]], areas.call(Flipbook.read_images(paths.first(2), fps: 4, width: 4, pad: "#0000ff").frames)

      # Of a photo that is read smaller, the size of the file counts.
      photo = File.join(directory, "photo.jpg")
      Tessel::Image.new(100, 90, fill: "#ff0000").write(photo)
      padded = Flipbook.read_images([photo], fps: 4, width: 6, pad: "#0000ff").frames.first
      assert_equal [6, 5], [padded.width, padded.height]

      output = File.join(directory, "slides.png")
      assert_equal ["#{output}\n", "", 0], run_command(*paths, "--fps", "4", "--pad", "#0000ff", "--frames", "1", "-o", output)
      assert_equal [frames[1].bytes], Flipbook.read(output).map(&:bytes)
      assert_equal 2, run_command(output, "--pad", "#000000", "-o", "x.gif").last
    end
  end

  def test_timing_rejects_invalid_delays
    assert_raise(ArgumentError) { Flipbook::Timing.delays(2, fps: 0) }
    [0, -1, 1.5].each { |count| assert_raise(ArgumentError) { Flipbook::Timing.delays(count, fps: 10) } }
    assert_raise(ArgumentError) { Flipbook::Timing.delays(2, delay: [0.1]) }
    [{ fps: Float::INFINITY }, { delay: Float::NAN }].each do |timing|
      assert_equal "delay and fps must be finite", assert_raise(ArgumentError) { Flipbook::Timing.delays(1, **timing) }.message
    end
    assert_raise(ArgumentError) { Flipbook::Timing.delays(1, fps: 24, delay: 0.1) }
  end

  def test_failed_writes_preserve_existing_gif_and_apng_files
    image = solid([255, 0, 0, 255])
    Dir.mktmpdir do |directory|
      gif = File.join(directory, "existing.gif")
      apng = File.join(directory, "existing.png")
      [gif, apng].each { |path| File.binwrite(path, "original") }

      assert_raise(ArgumentError) { Flipbook::GIF::Writer.open(gif, width: 2, height: 1, colors: 1) }
      assert_equal "original", File.binread(gif)
      assert_raise(ArgumentError) { Flipbook::APNG::Writer.open(apng, width: 2, height: 1, loop: -1) }
      assert_equal "original", File.binread(apng)

      assert_raise(RuntimeError) do
        Flipbook::GIF::Writer.open(gif, width: 2, height: 1) do |writer|
          writer.add(image, delay: 0.1)
          raise "interrupted"
        end
      end
      assert_equal "original", File.binread(gif)
      assert_raise(RuntimeError) do
        Flipbook::APNG::Writer.open(apng, width: 2, height: 1) do |writer|
          writer.add(image, delay: 0.1)
          raise "interrupted"
        end
      end
      assert_equal "original", File.binread(apng)
    end
  end

  def test_streamed_gif_replaces_existing_file_only_after_close
    Dir.mktmpdir do |directory|
      path = File.join(directory, "recording.gif")
      File.binwrite(path, "original")
      writer = Flipbook::GIF::Writer.open(path, width: 2, height: 1)
      assert_equal "original", File.binread(path)

      writer.add(solid([255, 0, 0, 255]), delay: 0.1)
      writer.close
      assert_equal 1, Flipbook.read(path).length
      assert_equal ["recording.gif"], Dir.children(directory)
    end
  end

  def test_sprite_sheets_become_animations_and_back
    colors = Array.new(5) { |index| [index * 50, 10, 200, index == 4 ? 128 : 255] }
    frames = colors.map { |color| Tessel::Image.new(3, 2, fill: color) }
    clip = Flipbook::Animation.new(frames:, delays: [Rational(1, 5)] * 5, loop: true)
    assert_equal [[15, 2], [3, 10], [15, 2]], [clip.sheet, clip.sheet(columns: 1), clip.sheet(columns: 9)].map { |image| [image.width, image.height] }
    [0, 1.5].each { |columns| assert_raise(ArgumentError) { clip.sheet(columns:) } }

    Dir.mktmpdir do |directory|
      sheet, animation, back = %w[sheet.png walk.apng back.png].map { |name| File.join(directory, name) }
      clip.sheet(columns: 3).write(sheet)
      read = Flipbook.read_sheet(sheet, columns: 3, rows: 2, fps: 5)
      assert_equal frames.map(&:bytes), read.frames.first(5).map(&:bytes)
      assert_equal [6, [0, 0, 0, 0], clip.delays.first], [read.frames.length, read.frames.last[0, 0], read.delays.last]
      error = assert_raise(ArgumentError) { Flipbook.read_sheet(sheet, columns: 2, fps: 5) }
      assert_match(/9x4, which is not divisible into 2x1 frames/, error.message)
      assert_raise(ArgumentError) { Flipbook.read_sheet(sheet, columns: 3, rows: 0, fps: 5) }

      _, err, status = run_command(sheet, "--grid", "3x2", "--fps", "5", "--frames", "0..4", "-o", animation)
      assert_equal 0, status, err
      assert_equal frames.map(&:bytes), Flipbook.read(animation).map(&:bytes)
      _, err, status = run_command(animation, "--sheet", "3", "-o", back)
      assert_equal 0, status, err
      assert_equal Tessel.read(sheet).bytes, Tessel.read(back).bytes
      assert_equal 2, run_command(sheet, "--grid", "3x2", "-o", animation, "--force").last
      assert_equal 2, run_command(animation, "--grid", "3x2", "--fps", "5", "-o", back, "--force").last
    end
  end

  def test_animations_are_cropped_and_joined
    colors = [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255]]
    frames = colors.each_index.map { |shift| Tessel::Image.from_rgba(3, 1, colors.rotate(shift).flatten.pack("C*")) }
    clip = Flipbook::Animation.new(frames: frames, delays: [Rational(1, 10), Rational(1, 5), Rational(3, 10)], loop: 2)

    cropped = clip.crop(1, 0, 2, 1)
    assert_equal [2, 1], [cropped.frames.first.width, cropped.frames.first.height]
    assert_equal colors.rotate(1), cropped.frames.map { |frame| frame[0, 0] }
    assert_equal 3, clip.frames.first.width
    assert_equal frames.map(&:bytes), clip.crop(0, 0, 3, 1).frames.map(&:bytes)
    [[2, 0, 2, 1], [-1, 0, 1, 1], [0, -1, 1, 1], [0, 1, 1, 1], [0, 0, 1, 2], [0, 0, 0, 1], [0, 0, 1, 0], [0.5, 0, 1, 1]].each do |area|
      assert_match(/\Athe crop .* must lie inside the 3x1 frame\z/, assert_raise(ArgumentError, area.inspect) { clip.crop(*area) }.message)
    end

    assert_equal [2, 4], [clip.slice(0..1).length, clip.boomerang.size]
    before = clip.frames.map(&:bytes)
    blue = clip.map { |frame| frame.tap { frame.fill_rect(0, 0, 1, 1, "#0000ff") } }
    assert_equal [[0, 0, 255, 255]] * 3 + [clip.delays, clip.loop], [*blue.frames.map { |frame| frame[0, 0] }, blue.delays, blue.loop]
    assert_equal before, clip.frames.map(&:bytes)
    assert_equal [1, 2, 3], clip.map.with_index { |frame, index| frame.crop(0, 0, index + 1, 1) }.frames.map(&:width)
    assert_raise(TypeError) { clip.map(&:width) }

    joined = clip + clip.reverse
    assert_equal [6, clip.duration * 2, 2], [joined.frames.length, joined.duration, joined.loop]
    assert_equal clip.delays + clip.delays.reverse, joined.delays
    assert_equal [clip.frames + clip.frames[1...-1].reverse, clip.delays + clip.delays[1...-1].reverse], clip.boomerang.to_a.first(2)
    assert_equal clip.slice(0..1), clip.slice(0..1).boomerang
    assert_raise(ArgumentError) { clip + cropped }
    assert_raise(TypeError) { clip + 1 }

    Dir.mktmpdir do |directory|
      source, output = %w[source.gif output.gif].map { |name| File.join(directory, name) }
      clip.write(source)
      assert_equal ["#{output}\n", "", 0], run_command(source, "--max-fps", "1", "--force", "-o", output)
      assert_equal clip.max_fps(1).delays, Flipbook.read_animation(output).delays
      File.delete(output)
      assert_equal ["#{output}\n", "", 0], run_command(source, "--boomerang", "-o", output)
      assert_equal 4, Flipbook.read(output).length
      File.delete(output)
      assert_equal ["#{output}\n", "", 0], run_command(source, "--crop", "2x1+1+0", "--width", "4", "-o", output)
      result = Flipbook.read_animation(output)
      assert_equal [4, 2], [result.frames.first.width, result.frames.first.height]
      assert_equal colors.rotate(1), result.frames.map { |frame| frame[0, 0] }
      assert_equal 1, run_command(source, "--crop", "4x1+0+0", "-o", output, "--force").last
      assert_equal 2, run_command(source, "--crop", "4x1", "-o", output, "--force").last
    end
  end

  def test_command_joins_animations_and_replaces_their_delays
    Dir.mktmpdir do |directory|
      first, second, still, output = %w[first.gif second.png still.png output.png].map { |name| File.join(directory, name) }
      red, blue = [[255, 0, 0, 255], [0, 0, 255, 255]].map { |color| solid(color) }
      Flipbook.write(first, [red, blue], delay: [0.1, 0.4], loop: 3)
      Flipbook.write(second, [blue, red], delay: 0.2)
      red.write(still)

      assert_equal ["#{output}\n", "", 0], run_command(first, second, "-o", output)
      joined = Flipbook.read_animation(output)
      assert_equal [red, blue, blue, red].map(&:bytes), joined.frames.map(&:bytes)
      assert_equal [[0.1, 0.4, 0.2, 0.2], 3], [joined.delays.map(&:to_f), joined.loop]

      assert_equal ["#{output}\n", "", 0], run_command(first, "--fps", "4", "--speed", "2", "--force", "-o", output)
      assert_equal [Rational(1, 8)] * 2, Flipbook.read_animation(output).delays

      [[first, still], [still, first, "--fps", "4"]].each do |arguments|
        _, message, status = run_command(*arguments, "--force", "-o", output)
        assert_equal ["flipbook: images and animations cannot be mixed: #{still} has no animation", 2], [message.lines.first.chomp, status]
      end
    end
  end

  def test_command_takes_a_folder_in_the_order_of_its_numbers
    Dir.mktmpdir do |folder|
      { "f10.png" => [30, 0, 0, 255], "f9.png" => [20, 0, 0, 255], "f1.PNG" => [10, 0, 0, 255], ".hidden.png" => [0, 0, 0, 255] }.each do |name, color|
        File.binwrite(File.join(folder, name), Tessel::PNG.encode(solid(color)))
      end
      File.write(File.join(folder, "notes.txt"), "text")
      output = File.join(folder, "out.gif")

      assert_equal ["#{output}\n", "", 0], run_command(folder, "--fps", "5", "-o", output)
      assert_equal [10, 20, 30], Flipbook.read_animation(output).frames.map { |frame| frame[0, 0][0] }
      empty = File.join(folder, "empty").tap { |path| Dir.mkdir(path) }
      assert_equal ["", "flipbook: no images in #{empty}\n", 1], run_command(empty, "--fps", "5", "-o", output)
    end
  end

  def test_command_explains_files_that_it_cannot_use
    Dir.mktmpdir do |directory|
      missing, text, still = %w[missing.png text.gif still.png].map { |name| File.join(directory, name) }
      File.write(text, "junk")
      solid([255, 0, 0, 255]).write(still)

      assert_equal ["", "flipbook: No such file or directory - #{missing}\n", 1], run_command("info", missing)
      assert_equal ["", "flipbook: #{text}: not a GIF or APNG file\n", 1], run_command("info", text)
      broken = File.join(directory, "broken.gif")
      File.binwrite(broken, "GIF89a")
      [["info", broken], [broken, "-o", File.join(directory, "new.gif")]].each do |arguments|
        assert_equal ["", "flipbook: #{broken}: truncated GIF data\n", 1], run_command(*arguments)
      end
      assert_equal ["", "flipbook: output directory not found: #{missing}\n", 1], run_command(still, "--fps", "2", "-o", File.join(missing, "a.gif"))
    end
  end

  def test_command_prints_its_version_and_help
    assert_equal ["#{Flipbook::VERSION}\n", "", 0], run_command("-v")
    assert_equal run_command("--help"), run_command("help")
  end

  private

  def channel_differences(first, second)
    first.bytes.bytes.zip(second.bytes.bytes).map { |before, after| (before - after).abs }
  end

  def run_command(*arguments)
    load_path = $LOAD_PATH.flat_map { |directory| ["-I", directory.to_s] }
    out, err, status = Open3.capture3(RbConfig.ruby, "-W0", *load_path, File.expand_path("../exe/flipbook", __dir__), *arguments)
    [out, err, status.exitstatus]
  end

  def solid(color)
    Tessel::Image.new(2, 1, fill: color)
  end

  # Each frame is [x, y, disposal, blend, pixels] and one pixel row high.
  def apng(width, height, frames, default: nil)
    data = ->(pixels) { Zlib::Deflate.deflate("\0".b + pixels.flatten.pack("C*")) }
    chunks = [["IHDR", [width, height, 8, 6, 0, 0, 0].pack("N2C5")], ["acTL", [frames.length, 0].pack("N2")]]
    chunks << ["IDAT", data.call(default)] if default
    sequence = -1
    frames.each_with_index do |(x, y, disposal, blend, pixels), index|
      size = [pixels.length, width].min
      chunks << ["fcTL", [sequence += 1, size, 1, x, y, 1, 10, disposal, blend].pack("N5n2C2")]
      chunks << (index.zero? && !default ? ["IDAT", data.call(pixels)] : ["fdAT", [sequence += 1].pack("N") + data.call(pixels)])
    end
    (chunks << ["IEND", ""]).each_with_object(Tessel::SIGNATURE.dup) { |(type, body), png| Tessel::PNG::Chunk.write(png, type, body) }
  end

  def unwrap_sub_blocks(bytes)
    output = "".b
    offset = 0
    loop do
      length = bytes.getbyte(offset)
      offset += 1
      break if length.zero?

      output << bytes.byteslice(offset, length)
      offset += length
    end
    output
  end

  def decode_lzw(bytes, minimum_code_size, expected_size: nil)
    clear_code = 1 << minimum_code_size
    end_code = clear_code + 1
    dictionary = Array.new(clear_code) { |index| [index] } + [nil, nil]
    next_code = end_code + 1
    code_width = minimum_code_size + 1
    bit_offset = 0
    previous = nil
    output = "".b
    ended = false
    loop do
      code = read_lzw_code(bytes, bit_offset, code_width)
      break if code.nil?

      bit_offset += code_width
      if code == clear_code
        dictionary = Array.new(clear_code) { |index| [index] } + [nil, nil]
        next_code = end_code + 1
        code_width = minimum_code_size + 1
        previous = nil
        next
      end
      if code == end_code
        ended = true
        break
      end

      entry = if code < dictionary.length && dictionary[code]
                dictionary[code]
              elsif code == next_code && previous
                previous + [previous.first]
              else
                raise "invalid test GIF LZW code"
              end
      output << entry.pack("C*")
      raise "test GIF LZW output exceeded frame size" if expected_size && output.bytesize > expected_size

      if previous && next_code < 4096
        dictionary[next_code] = previous + [entry.first]
        next_code += 1
        code_width += 1 if next_code == (1 << code_width) && code_width < 12
      end
      previous = entry
    end
    raise "test GIF LZW stream was truncated" unless ended && (!expected_size || output.bytesize == expected_size)

    output
  end

  def read_lzw_code(bytes, bit_offset, width)
    return nil if bit_offset + width > bytes.bytesize * 8

    value = 0
    width.times do |bit|
      value |= ((bytes.getbyte((bit_offset + bit) / 8) >> ((bit_offset + bit) % 8)) & 1) << bit
    end
    value
  end

  def gif_descriptors(bytes)
    offset = 13
    packed = bytes.getbyte(10)
    offset += 3 * (1 << ((packed & 7) + 1)) if (packed & 0x80).positive?
    descriptors = []
    until offset >= bytes.bytesize || bytes.getbyte(offset) == 0x3b
      case bytes.getbyte(offset)
      when 0x21
        offset += 2
        loop do
          length = bytes.getbyte(offset)
          offset += 1 + length
          break if length.zero?
        end
      when 0x2c
        left, top, width, height, flags = bytes.byteslice(offset + 1, 9).unpack("v4C")
        descriptors << [left, top, width, height]
        offset += 10
        offset += 3 * (1 << ((flags & 7) + 1)) if (flags & 0x80).positive?
        offset += 1
        loop do
          length = bytes.getbyte(offset)
          offset += 1 + length
          break if length.zero?
        end
      else
        raise "invalid test GIF"
      end
    end
    descriptors
  end

  def png_chunks(bytes)
    chunks = []
    offset = 8
    while offset < bytes.bytesize
      length = bytes.unpack1("N", offset:)
      type = bytes.byteslice(offset + 4, 4)
      data = bytes.byteslice(offset + 8, length)
      crc = bytes.unpack1("N", offset: offset + 8 + length)
      raise "invalid PNG CRC" unless Zlib.crc32(type + data) == crc

      chunks << [type, data]
      offset += length + 12
    end
    chunks
  end

  def chunk_crc(bytes, wanted_type, wanted_data)
    offset = 8
    while offset < bytes.bytesize
      length = bytes.unpack1("N", offset:)
      type = bytes.byteslice(offset + 4, 4)
      data = bytes.byteslice(offset + 8, length)
      return bytes.unpack1("N", offset: offset + 8 + length) if type == wanted_type && data == wanted_data

      offset += length + 12
    end
    nil
  end

end
