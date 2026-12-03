module Kino::AIFF
  # 80-bit IEEE 754 extended floating-point codec used by AIFF/AIFF-C COMM chunks.
  module IEEE80
    def self.decode(bytes : Bytes) : Float64
      raise Error.new("Expected 10 bytes for IEEE 80-bit float") if bytes.size < 10
      sign = (bytes[0] >> 7) & 0x01_u8
      exponent = ((bytes[0].to_i32 & 0x7F) << 8) | bytes[1].to_i32
      mantissa = IO::ByteFormat::BigEndian.decode(UInt64, bytes[2, 8])

      return 0.0 if exponent == 0 && mantissa == 0
      return sign == 1 ? -Float64::INFINITY : Float64::INFINITY if exponent == 0x7FFF

      val = Math.ldexp(mantissa.to_f64, exponent - 16383 - 63)
      sign == 1 ? -val : val
    end

    def self.encode(value : Float64) : Bytes
      out_bytes = Bytes.new(10, 0_u8)
      return out_bytes if value == 0.0 || !value.finite?

      sign = value < 0.0 ? 0x80_u8 : 0x00_u8
      frac, exp = Math.frexp(value.abs)
      ieee_exp = (exp - 1 + 16383).clamp(0, 0x7FFE)

      scaled = frac * 4_294_967_296.0
      hi = scaled.to_u64
      lo = ((scaled - hi.to_f64) * 4_294_967_296.0).round.to_u64
      mantissa = (hi << 32) | (lo & 0xFFFF_FFFF_u64)

      out_bytes[0] = sign | ((ieee_exp >> 8) & 0x7F).to_u8
      out_bytes[1] = (ieee_exp & 0xFF).to_u8
      IO::ByteFormat::BigEndian.encode(mantissa, out_bytes[2, 8])
      out_bytes
    end
  end
end
