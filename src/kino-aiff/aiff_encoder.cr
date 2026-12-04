module Kino::AIFF
  # Pure-Crystal streaming AIFF / AIFF-C encoder operating on any Crystal `IO`.
  # Emits `FORM/AIFF` for signed big-endian PCM (PCM8/16/24/32) and `FORM/AIFC`
  # for IEEE Float32 (`fl32`), G.711 A-law (`alaw`), and mu-law (`ulaw`).
  class Encoder
    getter sample_rate : Int32
    getter channels : Int32
    getter format : SampleFormat
    getter frames_written : Int64 = 0_i64

    @io : IO
    @start_pos : Int64? = nil
    @comm_frames_pos : Int64? = nil
    @ssnd_size_pos : Int64? = nil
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

      @start_pos = current_io_pos
      write_header(expected_frames || 0_i64)
    end

    def write_interleaved(samples : Slice(Float32)) : Nil
      raise Error.new("AIFF encoder already finished") if @finished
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
      @io.write_byte(0_u8) if @bytes_written.odd?

      start = @start_pos
      comm_pos = @comm_frames_pos
      ssnd_pos = @ssnd_size_pos
      return unless start && comm_pos && ssnd_pos

      be = IO::ByteFormat::BigEndian
      end_pos = @io.pos.to_i64
      form_size = Math.min(end_pos - start - 8, 0xFFFF_FFFF_i64).to_u32
      ssnd_size = Math.min(@bytes_written + 8, 0xFFFF_FFFF_i64).to_u32

      @io.pos = start + 4
      @io.write_bytes(form_size, be)
      @io.pos = comm_pos
      @io.write_bytes(@frames_written.to_u32, be)
      @io.pos = ssnd_pos
      @io.write_bytes(ssnd_size, be)
      @io.pos = end_pos
    rescue IO::Error
      # Non-seekable stream: headers already emitted with expected_frames
    end

    private def aifc? : Bool
      @format == SampleFormat::Float32 || @format == SampleFormat::ALaw || @format == SampleFormat::ULaw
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

    private def compression_fourcc : String
      case @format
      when SampleFormat::Float32 then "fl32"
      when SampleFormat::ALaw    then "alaw"
      when SampleFormat::ULaw    then "ulaw"
      else                            "NONE"
      end
    end

    private def write_header(frame_count : Int64) : Nil
      be = IO::ByteFormat::BigEndian
      data_bytes = frame_count * @channels * bytes_per_sample
      padded_data = data_bytes + (data_bytes.odd? ? 1_i64 : 0_i64)
      comm_size = aifc? ? 24_u32 : 18_u32
      fver_total = aifc? ? 12_i64 : 0_i64
      form_size = 4_i64 + fver_total + 8_i64 + comm_size.to_i64 + 8_i64 + 8_i64 + padded_data

      @io.write("FORM".to_slice)
      @io.write_bytes(Math.min(form_size, 0xFFFF_FFFF_i64).to_u32, be)
      @io.write((aifc? ? "AIFC" : "AIFF").to_slice)

      if aifc?
        @io.write("FVER".to_slice)
        @io.write_bytes(4_u32, be)
        @io.write_bytes(0xA280_5140_u32, be) # AIFF-C format version 1
      end

      @io.write("COMM".to_slice)
      @io.write_bytes(comm_size, be)
      @io.write_bytes(@channels.to_i16, be)
      @comm_frames_pos = current_io_pos
      @io.write_bytes(frame_count.to_u32, be)
      @io.write_bytes(bits_per_sample.to_i16, be)
      @io.write(IEEE80.encode(@sample_rate.to_f64))
      if aifc?
        @io.write(compression_fourcc.to_slice)
        @io.write(Bytes[0_u8, 0_u8]) # empty Pascal string + pad
      end

      @io.write("SSND".to_slice)
      @ssnd_size_pos = current_io_pos
      @io.write_bytes(Math.min(data_bytes + 8, 0xFFFF_FFFF_i64).to_u32, be)
      @io.write_bytes(0_u32, be) # offset
      @io.write_bytes(0_u32, be) # blockSize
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
