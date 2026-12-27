<h1 align="center">Flipbook</h1>

<p align="center">Write optimized animated GIF and APNG files from Ruby images.</p>

<p align="center">
  <a href="https://rubygems.org/gems/flipbook"><img src="https://badge.fury.io/rb/flipbook.svg" alt="Gem version"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%3E%3D3.1-CC342D?logo=ruby&amp;logoColor=white" alt="Ruby version"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-750014.svg" alt="License"></a>
</p>

[Formats](#formats) · [Installation](#installation) · [API](#api) · [Command line](#command-line) · [Examples](#examples) · [Development](#development)

---

Flipbook writes animated GIFs and APNGs from [`Tessel::Image`](https://github.com/rbgfx/tessel) frames. GIF palettes use Tessel's shared quantizer; APNG keeps full RGBA color. Both writers can crop unchanged frame regions.

## Formats

| Format | Colors | Transparency | Encoding |
| --- | --- | --- | --- |
| GIF | Up to 256 palette entries | One transparent palette index | GIF89a output with global or per-frame palettes and LZW |
| APNG (`.png`, `.apng`) | Full RGBA | Full alpha | PNG-compatible first frame, `acTL` / `fcTL` / `fdAT` animation chunks |

GIF uses a single global palette by default so colors stay stable across frames. Use `palette: :per_frame` when streaming frames with different color ranges. Delta cropping is most effective for opaque GIF frames; APNG supports alpha-safe cropped updates.

## Installation

~~~ruby
gem "flipbook"
~~~

Then run `bundle install`. Flipbook requires Ruby 3.1 or newer and Tessel 0.2 or newer.

## API

~~~ruby
require "flipbook"

frames = 60.times.map do |index|
  image = Tessel::Image.new(320, 240, fill: "#101827")
  image.fill_rect(index * 4 % 320, 100, 32, 32, "#38bdf8")
  image
end

Flipbook.write("animation.gif", frames, fps: 30, loop: true)
~~~

Frames can also be objects with a `to_image` method, such as charts of [Inkplot](https://github.com/rbgfx/inkplot).

Turn a folder of PNG, JPEG, PPM, or BMP images of one size into an animation. `read_images` returns an animation that you can [edit](#edit-an-animation). `width:` or `height:` shrinks each screenshot as soon as it is read, so hundreds of large ones fit into memory:

~~~ruby
paths = Dir["frames/*.png"].sort
Flipbook.read_images(paths, fps: 12, width: 160).write("frames.gif")
~~~

Photos often have different sizes. With a color as `pad:`, each one stands in the middle of a frame that is as large as the first image, or as `width:` and `height:`. Larger images are made smaller to fit:

~~~ruby
photos = Dir["photos/*.jpg"].sort
Flipbook.read_images(photos, delay: 2, width: 640, height: 480, pad: "#000000").write("slides.gif")
~~~

A sprite sheet holds the frames in one image. Name its columns and rows, from left to right and from top to bottom:

~~~ruby
walk = Flipbook.read_sheet("walk.png", columns: 8, rows: 2, fps: 12)
walk.write("walk.gif")
walk.slice(0..9).write("start.gif")
~~~

`sheet` goes the other way, and returns a `Tessel::Image` with all frames of an animation. That also shows a whole recording at a glance:

~~~ruby
Flipbook.read_animation("walk.gif").sheet(columns: 4).write("sheet.png")
~~~

Use `delay:` in seconds instead of `fps:`. It accepts one duration or one duration per frame; `Rational(1, 30)` avoids floating-point timing drift. GIF delays use cumulative centisecond rounding. Viewers may lengthen delays below 1/50 second.

### Stream a long animation

An array keeps every frame in memory. Pass an `Enumerator` instead, and `write` takes one frame at a time and forgets it after the next one:

~~~ruby
frames = Enumerator.new do |list|
  600.times do |index|
    image = Tessel::Image.new(320, 240, fill: "#101827")
    image.fill_rect(index % 320, 100, 32, 32, "#38bdf8")
    list << image
  end
end

Flipbook.write("long.gif", frames, fps: 30)
~~~

This works for GIF and APNG, and with any other `Enumerable`, such as `paths.lazy.map { |path| Tessel.read(path) }`. A global GIF palette needs all frames first, so streamed GIF frames have a palette each unless you pass your own list of colors as `palette:`.

When the frames come from your own loop, add them to a writer:

~~~ruby
Flipbook::GIF::Writer.open("recording.gif", width: 320, height: 240, palette: :per_frame) do |writer|
  30.times do |index|
    image = Tessel::Image.new(320, 240, fill: [index * 8, 24, 39])
    writer.add(image, delay: Rational(1, 30))
  end
end
~~~

`Flipbook::APNG::Writer.open` works the same way without a palette.

### Encode frames in parallel

Photographic GIF frames and shader output take the most time, because every pixel is matched with a palette of 256 colors. Large APNG frames that change everywhere, such as a scrolling page, take long too. `jobs:` encodes in that many processes at a time and writes the same file:

~~~ruby
Flipbook.write("animation.gif", frames, fps: 30, jobs: 4)
~~~

`GIF::Writer.open` and `APNG::Writer.open` take `jobs:` too. Processes come from `Process.fork`, so Windows and JRuby encode one frame at a time. Small or mostly unchanged frames gain little from it. The `flipbook` command uses up to eight processors.

### APNG and frame optimization

Use a `.png` or `.apng` path for full-color animation. The first frame remains a valid PNG for viewers that do not animate APNG:

~~~ruby
Flipbook.write("animation.png", frames, fps: 30, loop: true)
~~~

`optimize: false` writes full-size frames. The default crops each changed frame to its smallest bounding rectangle, and marks the unchanged pixels inside it as transparent so that the previous frame shows through. GIF frames are optimized when they are opaque, and one of the 256 palette entries is kept for transparency; a custom palette of 256 colors is only cropped. APNG cropping preserves alpha changes.

### Shrink animations made from videos

In frames from a video or a camera, almost every pixel changes a little, because recording and compression add noise. `fuzz:` keeps the previous color of each pixel whose channels all changed by at most that much:

~~~ruby
Flipbook.write("recording.gif", frames, fps: 15, fuzz: 8)
~~~

A 480×300 camera clip of 30 frames shrank from 2.0 MB to 1.1 MB with `fuzz: 4` and to 0.5 MB with `fuzz: 8`. The change is measured from the color that the animation still shows, so a slow fade never falls behind by more than `fuzz`. `fuzz:` works for GIF and APNG and defaults to 0, which keeps every change.

### Read an animation

Read GIF and APNG files as full-canvas `Tessel::Image` frames. The reader applies frame offsets, transparency, interlacing, blending, and disposal before returning:

~~~ruby
frames = Flipbook.read("animation.gif")
~~~

Use `Flipbook.read_animation` when you also need the timing, for example to convert between formats:

~~~ruby
animation = Flipbook.read_animation("animation.gif")
Flipbook.write("animation.png", animation.frames, delay: animation.delays, loop: animation.loop)
~~~

`delays` holds one `Rational` duration in seconds per frame. A stored delay of zero is reported as 1/10 second, which is how browsers play it.

`read` and `read_animation` keep every frame. `each_frame` yields one frame at a time and forgets it, for example to get a still image or to work through a long recording:

~~~ruby
Flipbook.each_frame("animation.gif").first.write("still.png")
~~~

`read_animation` also takes `width:` and `height:`, which resize each frame as soon as it is read.

### Edit an animation

Shorten, speed up, and shrink a recording. Every method returns a new animation:

~~~ruby
Flipbook.read_animation("animation.gif")
  .slice(10..40)
  .speed(1.5)
  .resize(width: 160)
  .write("short.gif")
~~~

- `slice(range)` keeps the frames in a range, counted from 0.
- `speed(factor)` divides the delays. Browsers slow down frames shorter than 1/50 second, so `speed` drops frames when an animation would become faster than that.
- `max_fps(rate)` drops frames so that at most that many are shown in a second, and keeps the speed. A GIF recording with 10 frames per second is much smaller than one with 30.
- `reverse` plays the frames backwards.
- `boomerang` plays them forwards and then backwards, so that a loop has no jump.
- `crop(x, y, width, height)` keeps an area of every frame, with `x` and `y` counted from the top left corner.
- `hold(seconds)` shows the last frame that much longer, so that the result of a recording can be read before it starts again.
- `fade(seconds)` lets every frame turn into the next one within that time, for a slide show. The last one turns into the first one, unless the animation plays only once. `fps:` sets how many images each second of a fade has, 20 by default.
- `first + second` plays one animation after another. Both must have the same size.
- `resize(width:, height:)` averages the source pixels of each new pixel. Give one side to keep the aspect ratio. Whole-number enlargements keep pixel art sharp.
- `write(path)` keeps the delays and the loop setting. It takes the other options of `Flipbook.write`, such as `colors:` and `loop:`.

`map` changes every frame, for example to add a progress bar. The block gets a copy of the frame and returns the new image:

~~~ruby
animation = Flipbook.read_animation("animation.gif")
last = animation.length - 1
animation.map.with_index do |frame, index|
  frame.fill_rect(0, frame.height - 4, frame.width * index / last, 4, "#38bdf8")
  frame
end.write("progress.gif")
~~~

`duration` returns the length in seconds, and `length` the number of frames.

`Flipbook.info` tells the same about a file without decoding its frames, for example to check an upload first:

~~~ruby
Flipbook.info("animation.gif") # => { width: 1280, height: 720, frames: 300, duration: (15/1), loop: true }
~~~

### Limits

`max_pixels:`, `max_frames:`, and `max_total_pixels:` can lower the decoder's resource limits for untrusted files. `max_total_pixels:` counts the pixels of all frames and defaults to 100 million, which is about 100 frames of 1280×720 pixels. Raise it for longer recordings of your own. The command reads up to 500 million:

~~~ruby
Flipbook.read_animation("animation.gif", max_total_pixels: 1_000_000_000, width: 640)
~~~

### API contracts

- `Flipbook.write(path, frames, fps: or delay:)` requires an array or another `Enumerable` of one or more same-sized `Tessel::Image` objects and a `.gif`, `.png`, or `.apng` output path.
- `GIF::Writer#add` raises `TypeError` for non-image frames and `ArgumentError` for invalid dimensions or timing.
- `APNG::Writer#add` accepts positive numeric delays in seconds and raises for frames that do not match the canvas dimensions.
- `Flipbook.read(path)` returns fully composited GIF or APNG frames. It raises `Flipbook::Error` for malformed streams, for PNG files without animation, and for files over its configured limits.
- GIF palette colors are RGB triples of integer channels from 0 to 255. GIF transparency is binary; partial alpha is encoded as an opaque palette color.

## Command line

The `flipbook` command turns images into an animation, makes the same edits, and converts between GIF and APNG:

~~~sh
flipbook frames/ --fps 12 --width 160 -o frames.gif
flipbook info animation.gif
flipbook info *.gif
flipbook animation.gif --frames 10..40 --speed 1.5 --width 160 -o short.gif
flipbook animation.gif --reverse --no-loop -o reversed.apng
flipbook animation.gif --max-fps 10 -o small.gif
flipbook animation.gif --boomerang -o swing.gif
flipbook animation.gif --hold 2 -o readable.gif
flipbook photos --delay 2 --fade 0.5 --width 640 -o slides.gif
flipbook animation.gif --fps 12 -o slower.gif
flipbook intro.gif main.apng -o joined.gif
flipbook walk.png --grid 8x2 --fps 12 -o walk.gif
flipbook walk.gif --sheet 4 -o sheet.png
~~~

Images need `--fps` or `--delay` in seconds and become frames in the order given. For GIF and APNG files, these options replace the delay of every frame. Several of them play one after another, and must have the same size. The edits run in the order frames, speed, reverse, boomerang, hold, max-fps, crop, size, fade. `--crop 320x240+10+20` keeps an area of 320×240 pixels that begins 10 pixels from the left and 20 from the top. `--pad "#000000"` puts images of different sizes into frames of one size. `--frames 10..` runs to the end, `--frames 10` keeps one frame, and `--frames=-5..` keeps the last five frames. `--fuzz 8` shrinks animations made from videos. `--jobs 1` encodes the frames in one process. `--max-total-pixels 1000000000` reads long recordings. An existing output file is replaced only with `--force`. `flipbook --help` lists every option.

## Examples

Generate a rotating square, a color gradient, and transparent GIF/APNG samples:

~~~sh
ruby examples/generate.rb
~~~

![A blue square rotating in an animated GIF](docs/assets/spinning-square.gif)

Pass an output directory as the first argument to choose where the files are written.

GIF format acknowledgement: The Graphics Interchange Format© is the Copyright property of CompuServe Incorporated. GIF® is a Service Mark property of CompuServe Incorporated.

## Development

~~~sh
bundle install
bundle exec rake verify
~~~

Optional external checks for generated files are listed in [docs/verification.md](docs/verification.md).

## License

[MIT](LICENSE.txt)
