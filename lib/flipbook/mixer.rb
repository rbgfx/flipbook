# frozen_string_literal: true

module Flipbook
  # Makes the images between two others of the same size, for a fade.
  module Mixer
    ROW_PARTS = 256
    private_constant :ROW_PARTS

    module_function

    # The amount goes from 0 for the first image to 1 for the second one.
    def between(first, second, amount)
      share = (amount * ROW_PARTS).round
      opaque = [first, second].all? { |image| opaque?(image) }
      bytes = opaque ? mix(first.bytes, second.bytes, share) : mix_transparent(first.bytes, second.bytes, amount)
      Tessel::Image.from_rgba(first.width, first.height, bytes)
    end

    def opaque?(image) = !image.bytes.b.match?(/\G(?:...\xFF)*+(?!\z)/mn)

    # Treats all bytes as one large number, which takes a fraction of the time of a loop. Every other byte becomes
    # zero, so that a product has room for its 16 bits.
    def mix(first, second, share)
      size = first.bytesize
      mask = ("00FF" * (size / 2)).to_i(16)
      half = ("0080" * (size / 2)).to_i(16)
      one, other = [first, second].map { |bytes| bytes.unpack1("H*").to_i(16) }
      low, high = [0, 8].map do |shift|
        (((((one >> shift) & mask) * (ROW_PARTS - share)) + (((other >> shift) & mask) * share) + half) >> 8) & mask
      end
      [(low | (high << 8)).to_s(16).rjust(size * 2, "0")].pack("H*")
    end

    # A pixel counts as much as it is opaque, so the hidden color of transparent ones does not show.
    def mix_transparent(first, second, amount)
      first.unpack("C*").each_slice(4).zip(second.unpack("C*").each_slice(4)).flat_map do |one, other|
        next one if one == other

        weights = [one[3] * (1 - amount), other[3] * amount]
        alpha = weights.sum
        next [0, 0, 0, 0] unless alpha.positive?

        [*(0..2).map { |channel| (((one[channel] * weights[0]) + (other[channel] * weights[1])) / alpha).round }, alpha.round]
      end.pack("C*")
    end
    private_class_method :opaque?, :mix, :mix_transparent
  end
end
