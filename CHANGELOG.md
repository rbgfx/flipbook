# Changelog

## [0.12.0] - 2026-12-30

- Take PGM and PBM images from folders too, with Tessel 0.7.0 or newer.
- Point to `Flipbook.read_images` when the frames of `Flipbook.write` are names of files.
- Write APNG animations to a pipe, which `Flipbook::APNG::Writer` refused with `Illegal seek`.

## [0.11.0] - 2026-12-28

- Print the help with `flipbook help` too, as the other commands of rbgfx do.
- Take objects with a `to_image` method as frames, such as charts of Inkplot, sketches of Gesso, and pipelines of Retouch.
- Name the broken file in the errors of the `flipbook` command.
- Write large GIF files in less time and with less memory. Opaque frames are recognized faster, and `jobs:` covers more of the work.
- Write animations with small changes, such as screen recordings, faster with `jobs:`. Each frame had its own process, which took longer than to encode the frame. The command uses `jobs:` by default.
- Resize animations in which little moves, such as screen recordings, in about a fifth of the time, with the same pixels.
- Describe several files at once with `flipbook info *.gif`. It decodes no frames any more, and works for files of any length.
- Tell the size, number of frames, duration, and loop setting of a file with `Flipbook.info`.
- Read up to 500 million pixels in the command, such as 27 seconds of 1280x720 at 20 frames per second. Longer files stopped after 5 seconds. The error names the option `--max-total-pixels`.
- Name the file, not a temporary one, when its folder does not exist.
- Explain an `--fps` that is not finite, such as `1e400`, which ended the command with an error of Ruby.
- Let images turn into each other, for a slide show, with `Animation#fade` or `--fade 0.5` in the command.
- Make an animation from images of different sizes with a color as `pad:` in `read_images`, or `--pad "#000000"` in the command. Each image stands in the middle of a frame, and larger ones are made smaller to fit.
- Keep one frame with `--frames 10` in the command, for example to save it as a still image.
- Change every frame with `Animation#map`, for example to write on a recording. `map` went through the list of frames, the delays, and the loop setting.
- Return the number of frames from `Animation#length` and `Animation#size`. Both returned 3.
- Correct the RBS signatures of `Writer.open`, which returns a writer when it gets no block.

## [0.10.0] - 2026-12-26

- Take a folder of images, as in `flipbook frames/ --fps 12 -o frames.gif`. The frames follow the numbers in their names, so `frame10.png` comes after `frame9.png`.
- Use up to eight processors in the command. It used one without `--jobs`.
- Make an animation smaller with `Animation#max_fps` or `--max-fps`, which drop frames and keep the speed.
- Play an animation forwards and then backwards with `Animation#boomerang` or `--boomerang`, so that its loop has no jump.
- Write GIF animations in 15 to 40% less time. The files stay the same.
- Compare frames with `fuzz` in less than half the time.
- Name the valid values when an option has an unknown one.
- End without a list of running methods when Ctrl-C stops the command.

## [0.9.0] - 2026-12-26

- Add `Animation#hold` and `--hold`, which show the last frame longer before the animation starts again.
- Turn photos upright in `read_images` and the command. Photos from a phone lay on their side.
- Shrink large JPEG photos with `read_images(width:)` in about a fifth of the time and memory. Needs a Tessel newer than 0.5.0.
- Run the command with YJIT on Ruby 3.3 or newer. Resizing an animation takes about 40% less time.

## [0.8.0] - 2026-12-25

- Turn a sprite sheet into an animation with `Flipbook.read_sheet`, and an animation into a sprite sheet with `Animation#sheet`. The command has `--grid 8x2` and `--sheet 8`.
- Name JPEG among the images that `read_images` and the command read. It works with Tessel 0.5.0 or newer.

## [0.7.0] - 2026-12-25

- Read GIF files that browsers show in spite of small faults: frames that reach past the canvas or hold extra pixels, undefined disposal methods, and unusual code sizes. They raised an error.
- Change the frame rate of a GIF or APNG file with `--fps` or `--delay` in the command. It failed with "unknown image format".
- Play several GIF or APNG files one after another with `flipbook intro.gif main.apng -o joined.gif`.

## [0.6.0] - 2026-12-25

- Cut an area out of an animation with `Animation#crop`, and with `--crop 320x240+10+20` in the command. Play one animation after another with `+`.
- Add `Flipbook.each_frame`, which reads a GIF or APNG file one frame at a time without keeping the others in memory.
- Add `width:` and `height:` to `read_images` and `read_animation`, which resize each frame as soon as it is read. The command does the same with `--width` and `--height`, and needed 0.55 GB instead of 2.1 GB for 300 screenshots of 1440×900 pixels at `--width 640`.
- Add `--max-total-pixels` to the command, and name `max_total_pixels:` in the error. The command could not read long screen recordings that it had written, because the limit was fixed at 100 million pixels.
- Add `jobs:` to `Flipbook.write` and both writers, and `--jobs` to the command, to encode several GIF or APNG frames at a time in separate processes. The file is the same.
- Add `fuzz:` to `Flipbook.write` and both writers, and `--fuzz` to the command, to keep pixels that hardly changed since the previous frame. GIF and APNG files made from videos become several times smaller.
- Speed up GIF reading, by about a third for screen recordings and a sixth for camera clips.
- Name a file that is not an animation, and an output directory that does not exist, in the errors of the command.

## [0.5.0] - 2026-12-24

- Speed up GIF reading and changed-region detection.
- Speed up GIF output of frames with large areas of one color or few changes, such as screen recordings.
- Write only the changed pixels of each GIF and APNG frame. Files with small changes spread over the canvas become several times smaller, and dithered GIF backgrounds no longer shimmer.
- Decode transparent GIF pixels as transparent when the background color index differs from the transparent index.
- Clear disposed GIF frames and uncovered canvas areas to transparent, as browsers do. Opaque frames used the background color.
- Read GIF files whose transparent index is outside the palette.
- Keep the GIF writer usable after it rejects a frame with an excessive delay.
- Accept transparent frames in `Flipbook.write` with `palette: :per_frame`.
- Accept an `Enumerator` or another `Enumerable` in `Flipbook.write`, and write its frames one at a time without keeping them in memory.
- Add `Flipbook.read_animation`, which returns frames with their delays and loop setting.
- Read APNG files with `Flipbook.read` and `Flipbook.read_animation`.
- Add `Flipbook.read_images` and `flipbook IMAGE... --fps N -o FILE`, which make an animation from image files.
- Edit animations with `Animation#slice`, `speed`, `reverse`, `resize`, and `write`.
- Add a `flipbook` command that edits, converts, and describes GIF and APNG files.

## [0.4.1] - 2026-09-26

- Preserve existing GIF and APNG files if writing a replacement fails.

## [0.4.0] - 2026-09-25

- Read composited GIF frames with configurable image, frame, and total-pixel limits.
- Improve APNG writing and changed-region encoding.

## [0.3.0] - 2026-09-25

- Add GIF reading with LZW decoding, interlace handling, frame composition, and disposal methods.
- Clear transparent GIF frames correctly and retain delta cropping for opaque animations.

## [0.2.0] - 2026-09-25

- Add APNG writing with rational frame delays, alpha, and changed-region cropping.
- Crop unchanged regions in opaque GIF frames to reduce animation size.

## [0.1.0] - 2026-09-25

Initial release
