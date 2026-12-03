module Kino::AIFF
  # G.711 mu-law and A-law companding codec for AIFF-C and CAF streams.
  module G711
    def self.decode_ulaw(byte : UInt8) : Float32
      inv = (~byte).to_i32 & 0xFF
      sign = (inv & 0x80) != 0
      exponent = (inv >> 4) & 0x07
      mantissa = inv & 0x0F
      sample = ((mantissa << 3) + 0x84) << exponent
      sample -= 0x84
      pcm = sign ? -sample : sample
      (pcm.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
    end

    def self.encode_ulaw(sample : Float32) : UInt8
      clamped = sample.clamp(-1.0_f32, 1.0_f32)
      pcm = (clamped * 32767.0_f32).round.to_i32
      sign = pcm < 0 ? 0x80 : 0x00
      mag = Math.min(pcm.abs + 0x84, 0x7FFF)
      exponent = 7
      mask = 0x4000
      while exponent > 0 && (mag & mask) == 0
        exponent -= 1
        mask >>= 1
      end
      mantissa = (mag >> (exponent + 3)) & 0x0F
      (~(sign | (exponent << 4) | mantissa) & 0xFF).to_u8
    end

    def self.decode_alaw(byte : UInt8) : Float32
      val = (byte ^ 0x55_u8).to_i32
      sign = (val & 0x80) != 0
      exponent = (val >> 4) & 0x07
      mantissa = val & 0x0F
      sample = if exponent == 0
                 (mantissa << 4) + 8
               else
                 ((mantissa << 4) + 0x108) << (exponent - 1)
               end
      pcm = sign ? sample : -sample
      (pcm.to_f32 / 32768.0_f32).clamp(-1.0_f32, 1.0_f32)
    end

    def self.encode_alaw(sample : Float32) : UInt8
      clamped = sample.clamp(-1.0_f32, 1.0_f32)
      pcm = (clamped * 32767.0_f32).round.to_i32
      sign = pcm >= 0 ? 0x80 : 0x00
      mag = Math.min(pcm.abs, 0x7FFF)
      encoded = if mag < 256
                  mag >> 4
                else
                  exponent = 7
                  mask = 0x4000
                  while exponent > 1 && (mag & mask) == 0
                    exponent -= 1
                    mask >>= 1
                  end
                  mantissa = (mag >> (exponent + 3)) & 0x0F
                  (exponent << 4) | mantissa
                end
      ((sign | encoded) ^ 0x55).to_u8
    end
  end
end
