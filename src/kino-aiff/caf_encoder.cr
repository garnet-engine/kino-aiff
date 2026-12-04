module Kino::CAF
  # Pure-Crystal streaming Apple CAF (`caff`) encoder operating on any Crystal `IO`.
  # Emits `-1` unknown data chunk size for non-seekable streams (standard CAF streaming)
  # and backpatches exact chunk size on `#finish` when the backing `IO` is seekable.
  class Encoder
    getter sample_rate : Int32
    getter channels : Int32
    getter format : SampleFormat
    getter frames_written : Int64 = 0_i64

    @io : IO
    @data_size_pos : Int64? = nil
    @bytes_written : Int64 = 0_i64
    @finished : Bool = false

    def initialize(
      @io : IO,
      @sample_rate : Int32 = 48_000,
      @channels : Int32 = 2,
      @format : SampleFormat = SampleFormat::PCM16,
      *,
      expected_frames : Int64? = nil,
    )
      raise ArgumentError.new("Invalid sample_rate: #{@sample_rate}") unless @sample_rate > 0
      raise ArgumentError.new("Invalid channels: #{@channels}") unless (1..16).includes?(@channels)

      write_header(expected_frames)
    end

    def write_interleaved(samples : Slice(Float32)) : Nil
      raise Error.new("CAF encoder already finished") if @finished
      raise ArgumentError.new("Sample count must be a multiple of channels (#{@channels})") unless samples.size % @channels == 0
      return if samples.empty?

      frames = samples.size // @channels
      buf = Bytes.new(samples.size * bytes_per_sample)
      encode_samples(samples, buf)
      @io.write(buf)
      @bytes_written += buf.size
      @frames_written += frames
    end

    def finish : Nil
      return if @finished
      @finished = true

      size_pos = @data_size_pos
      return unless size_pos
      end_pos = @io.pos.to_i64
      @io.pos = size_pos
      @io.write_bytes(@bytes_written + 4_i64, IO::ByteFormat::BigEndian)
      @io.pos = end_pos
    rescue IO::Error
      # Non-seekable stream: data chunk size remains -1 (standard streaming CAF)
    end

    private def bits_per_sample : Int32
      case @format
      when SampleFormat::PCM8, SampleFormat::ALaw, SampleFormat::ULaw then 8
      when SampleFormat::PCM16                                        then 16
      when SampleFormat::PCM24                                        then 24
      when SampleFormat::PCM32, SampleFormat::Float32                 then 32
      else                                                                 16
      end
    end

    private def bytes_per_sample : Int32
      bits_per_sample // 8
    end

    private def format_id : String
      case @format
      when SampleFormat::ALaw then "alaw"
      when SampleFormat::ULaw then "ulaw"
      else                         "lpcm"
      end
    end

    private def format_flags : UInt32
      @format == SampleFormat::Float32 ? Decoder::FLAG_IS_FLOAT : 0_u32
    end

    private def write_header(expected_frames : Int64?) : Nil
      be = IO::ByteFormat::BigEndian
      # CAF file header
      @io.write("caff".to_slice)
      @io.write_bytes(1_u16, be) # version
      @io.write_bytes(0_u16, be) # flags

      # desc chunk
      @io.write("desc".to_slice)
      @io.write_bytes(32_i64, be)
      @io.write_bytes(@sample_rate.to_f64, be)
      @io.write(format_id.to_slice)
      @io.write_bytes(format_flags, be)
      @io.write_bytes((@channels * bytes_per_sample).to_u32, be) # bytes per packet
      @io.write_bytes(1_u32, be)                                 # frames per packet
      @io.write_bytes(@channels.to_u32, be)
      @io.write_bytes(bits_per_sample.to_u32, be)

      # data chunk
      @io.write("data".to_slice)
      @data_size_pos = current_io_pos
      initial_size = expected_frames ? (expected_frames * @channels * bytes_per_sample + 4_i64) : -1_i64
      @io.write_bytes(initial_size, be)
      @io.write_bytes(0_u32, be) # editCount
    end

    private def encode_samples(samples : Slice(Float32), dst : Bytes) : Nil
      be = IO::ByteFormat::BigEndian
      bps = bytes_per_sample
      samples.each_with_index do |raw_sample, idx|
        sample = raw_sample.finite? ? raw_sample.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
        off = idx * bps
        case @format
        when SampleFormat::PCM8
          dst[off] = (sample * 127.0_f32).round.to_i8.to_u8!
        when SampleFormat::PCM16
          val = (sample * 32767.0_f32).round.to_i32.clamp(-32768, 32767).to_i16
          be.encode(val, dst[off, 2])
        when SampleFormat::PCM24
          val = (sample.to_f64 * 8_388_607.0).round.to_i32.clamp(-8_388_608, 8_388_607)
          dst[off] = ((val >> 16) & 0xFF).to_u8
          dst[off + 1] = ((val >> 8) & 0xFF).to_u8
          dst[off + 2] = (val & 0xFF).to_u8
        when SampleFormat::PCM32
          val = (sample.to_f64 * 2_147_483_647.0).round.to_i64.clamp(-2_147_483_648_i64, 2_147_483_647_i64).to_i32
          be.encode(val, dst[off, 4])
        when SampleFormat::Float32
          be.encode(sample, dst[off, 4])
        when SampleFormat::ALaw
          dst[off] = ::Kino::PCM::G711.encode_alaw(sample)
        when SampleFormat::ULaw
          dst[off] = ::Kino::PCM::G711.encode_ulaw(sample)
        end
      end
    end

    private def current_io_pos : Int64?
      @io.pos.to_i64
    rescue IO::Error
      nil
    end
  end

  def self.encode(
    io : IO,
    samples : Slice(Float32),
    *,
    sample_rate : Int32 = 48_000,
    channels : Int32 = 2,
    format : SampleFormat = SampleFormat::PCM16,
  ) : Nil
    enc = Encoder.new(io, sample_rate, channels, format, expected_frames: (samples.size // channels).to_i64)
    enc.write_interleaved(samples)
    enc.finish
  end

  def self.encode(
    samples : Slice(Float32),
    *,
    sample_rate : Int32 = 48_000,
    channels : Int32 = 2,
    format : SampleFormat = SampleFormat::PCM16,
  ) : Bytes
    io = IO::Memory.new
    encode(io, samples, sample_rate: sample_rate, channels: channels, format: format)
    io.to_slice
  end
end
