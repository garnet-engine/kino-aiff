module Kino::CAF
  # Pure-Crystal streaming Apple Core Audio Format (`caff`) decoder operating on any Crystal `IO`.
  # Supports big/little-endian linear PCM (8/16/24/32-bit), IEEE Float32/Float64, and G.711 u-law/A-law.
  class Decoder
    private enum Coding
      SignedBE
      SignedLE
      Float32BE
      Float32LE
      Float64BE
      Float64LE
      ULaw
      ALaw
    end

    FLAG_IS_FLOAT         = 0x0000_0001_u32
    FLAG_IS_LITTLE_ENDIAN = 0x0000_0002_u32

    getter sample_rate : Int32
    getter channels : Int32
    getter bits_per_sample : Int32
    getter total_frames : Int64?
    getter current_frame : Int64 = 0_i64

    @io : IO
    @coding : Coding = Coding::SignedBE
    @bytes_per_packet : Int32 = 4
    @bytes_per_sample : Int32 = 2
    @data_offset : Int64? = nil
    @raw_buf : Bytes = Bytes.empty

    def initialize(@io : IO)
      @sample_rate = 0
      @channels = 0
      @bits_per_sample = 0
      @total_frames = nil
      parse_headers!
    end

    def seek(frame : Int64) : Nil
      raise ArgumentError.new("CAF seek frame must be non-negative") if frame < 0
      offset = @data_offset || raise Error.new("Cannot seek non-seekable CAF stream")
      clamped = if tf = @total_frames
                  frame > tf ? tf : frame
                else
                  frame
                end
      @io.pos = offset + clamped * @bytes_per_packet
      @current_frame = clamped
    end

    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      requested = (buffer.size // @channels).to_i64
      to_read = if tf = @total_frames
                  remaining = tf - @current_frame
                  requested < remaining ? requested : remaining
                else
                  requested
                end
      return 0 if to_read <= 0

      byte_len = (to_read * @bytes_per_packet).to_i
      @raw_buf = Bytes.new(byte_len) if @raw_buf.size < byte_len
      slice = @raw_buf[0, byte_len]
      actual = read_up_to(slice)
      frames_read = actual // @bytes_per_packet
      return 0 if frames_read <= 0

      decode_frames(slice[0, frames_read * @bytes_per_packet], buffer, frames_read)
      @current_frame += frames_read
      frames_read
    end

    private def parse_headers! : Nil
      be = IO::ByteFormat::BigEndian
      header = Bytes.new(8)
      raise Error.new("Truncated CAF header") unless read_exact(header)
      raise Error.new("Not an Apple CAF stream") unless String.new(header[0, 4]) == "caff"

      found_desc = false
      found_data = false
      data_bytes : Int64? = nil
      chunk_hdr = Bytes.new(12)

      while read_exact(chunk_hdr)
        chunk_id = String.new(chunk_hdr[0, 4])
        chunk_size = be.decode(Int64, chunk_hdr[4, 8])

        case chunk_id
        when "desc"
          parse_desc_chunk!(chunk_size)
          found_desc = true
        when "data"
          edit_count = Bytes.new(4)
          raise Error.new("Truncated CAF data header") unless read_exact(edit_count)
          @data_offset = current_io_pos
          data_bytes = chunk_size >= 4 ? (chunk_size - 4) : nil
          found_data = true
          break
        else
          raise Error.new("Invalid CAF chunk size for #{chunk_id}: #{chunk_size}") if chunk_size < 0
          skip_bytes(chunk_size)
        end
      end

      raise Error.new("Missing CAF desc chunk") unless found_desc
      raise Error.new("Missing CAF data chunk") unless found_data
      @total_frames = compute_total_frames(data_bytes)
    end

    private def parse_desc_chunk!(chunk_size : Int64) : Nil
      be = IO::ByteFormat::BigEndian
      raise Error.new("Invalid CAF desc chunk size: #{chunk_size}") unless chunk_size == 32
      desc = Bytes.new(32)
      raise Error.new("Truncated CAF desc chunk") unless read_exact(desc)

      @sample_rate = be.decode(Float64, desc[0, 8]).round.to_i
      format_id = String.new(desc[8, 4])
      flags = be.decode(UInt32, desc[12, 4])
      @bytes_per_packet = be.decode(UInt32, desc[16, 4]).to_i
      frames_per_packet = be.decode(UInt32, desc[20, 4]).to_i
      @channels = be.decode(UInt32, desc[24, 4]).to_i
      @bits_per_sample = be.decode(UInt32, desc[28, 4]).to_i

      raise Error.new("Invalid CAF sample rate: #{@sample_rate}") unless @sample_rate > 0
      raise Error.new("Unsupported CAF channel count: #{@channels}") unless (1..16).includes?(@channels)
      raise Error.new("Unsupported CAF frames_per_packet: #{frames_per_packet}") unless frames_per_packet == 1

      resolve_coding!(format_id, flags)
    end

    private def resolve_coding!(format_id : String, flags : UInt32) : Nil
      is_float = (flags & FLAG_IS_FLOAT) != 0
      is_le = (flags & FLAG_IS_LITTLE_ENDIAN) != 0

      case format_id
      when "lpcm"
        resolve_lpcm!(is_float, is_le)
      when "ulaw"
        @coding = Coding::ULaw
        @bits_per_sample = 8
        @bytes_per_sample = 1
      when "alaw"
        @coding = Coding::ALaw
        @bits_per_sample = 8
        @bytes_per_sample = 1
      else
        raise Error.new("Unsupported CAF format ID: #{format_id.inspect}")
      end

      min_packet = @channels * @bytes_per_sample
      @bytes_per_packet = min_packet if @bytes_per_packet == 0
      raise Error.new("Invalid CAF bytes_per_packet: #{@bytes_per_packet}") if @bytes_per_packet < min_packet
    end

    private def resolve_lpcm!(is_float : Bool, is_le : Bool) : Nil
      if is_float
        case @bits_per_sample
        when 32
          @coding = is_le ? Coding::Float32LE : Coding::Float32BE
          @bytes_per_sample = 4
        when 64
          @coding = is_le ? Coding::Float64LE : Coding::Float64BE
          @bytes_per_sample = 8
        else
          raise Error.new("Unsupported CAF float bit depth: #{@bits_per_sample}")
        end
      else
        unless {8, 16, 24, 32}.includes?(@bits_per_sample)
          raise Error.new("Unsupported CAF PCM bit depth: #{@bits_per_sample}")
        end
        @coding = is_le ? Coding::SignedLE : Coding::SignedBE
        @bytes_per_sample = @bits_per_sample // 8
      end
    end

    private def compute_total_frames(data_bytes : Int64?) : Int64?
      if offset = @data_offset
        @io.seek(0, IO::Seek::End)
        avail = Math.max(0_i64, @io.pos.to_i64 - offset)
        @io.pos = offset
        effective = data_bytes ? Math.min(data_bytes, avail) : avail
        effective // @bytes_per_packet
      else
        data_bytes ? data_bytes // @bytes_per_packet : nil
      end
    end

    private def decode_frames(src : Bytes, dst : Slice(Float32), frames : Int32) : Nil
      out_idx = 0
      frames.times do |frame_idx|
        frame_off = frame_idx * @bytes_per_packet
        @channels.times do |channel|
          off = frame_off + channel * @bytes_per_sample
          dst[out_idx] = decode_sample(src, off).clamp(-1.0_f32, 1.0_f32)
          out_idx += 1
        end
      end
    end

    private def decode_sample(src : Bytes, off : Int32) : Float32
      case @coding
      when Coding::SignedBE  then decode_signed_be(src, off)
      when Coding::SignedLE  then decode_signed_le(src, off)
      when Coding::Float32BE then finite_f32(IO::ByteFormat::BigEndian.decode(Float32, src[off, 4]))
      when Coding::Float32LE then finite_f32(IO::ByteFormat::LittleEndian.decode(Float32, src[off, 4]))
      when Coding::Float64BE then finite_f64(IO::ByteFormat::BigEndian.decode(Float64, src[off, 8]))
      when Coding::Float64LE then finite_f64(IO::ByteFormat::LittleEndian.decode(Float64, src[off, 8]))
      when Coding::ULaw      then ::Kino::PCM::G711.decode_ulaw(src[off])
      when Coding::ALaw      then ::Kino::PCM::G711.decode_alaw(src[off])
      else                        0.0_f32
      end
    end

    private def finite_f32(val : Float32) : Float32
      val.finite? ? val : 0.0_f32
    end

    private def finite_f64(val : Float64) : Float32
      val.finite? ? val.to_f32 : 0.0_f32
    end

    private def decode_signed_be(src : Bytes, off : Int32) : Float32
      be = IO::ByteFormat::BigEndian
      case @bits_per_sample
      when  8 then src[off].to_i8!.to_f32 / 128.0_f32
      when 16 then be.decode(Int16, src[off, 2]).to_f32 / 32768.0_f32
      when 24
        raw = (src[off].to_i32 << 16) | (src[off + 1].to_i32 << 8) | src[off + 2].to_i32
        raw -= 16_777_216 if (raw & 0x800000) != 0
        raw.to_f32 / 8_388_608.0_f32
      when 32 then (be.decode(Int32, src[off, 4]).to_f64 / 2_147_483_648.0).to_f32
      else         0.0_f32
      end
    end

    private def decode_signed_le(src : Bytes, off : Int32) : Float32
      le = IO::ByteFormat::LittleEndian
      case @bits_per_sample
      when  8 then src[off].to_i8!.to_f32 / 128.0_f32
      when 16 then le.decode(Int16, src[off, 2]).to_f32 / 32768.0_f32
      when 24
        raw = src[off].to_i32 | (src[off + 1].to_i32 << 8) | (src[off + 2].to_i32 << 16)
        raw -= 16_777_216 if (raw & 0x800000) != 0
        raw.to_f32 / 8_388_608.0_f32
      when 32 then (le.decode(Int32, src[off, 4]).to_f64 / 2_147_483_648.0).to_f32
      else         0.0_f32
      end
    end

    private def current_io_pos : Int64?
      @io.pos.to_i64
    rescue IO::Error
      nil
    end

    private def skip_bytes(count : Int64) : Nil
      return if count <= 0
      begin
        @io.seek(count, IO::Seek::Current)
        return
      rescue IO::Error
      end
      remaining = count
      scratch = Bytes.new(4096)
      while remaining > 0
        want = remaining < scratch.size ? remaining.to_i : scratch.size
        n = @io.read(scratch[0, want])
        raise Error.new("Unexpected EOF while skipping CAF chunk") if n == 0
        remaining -= n
      end
    end

    private def read_exact(buf : Bytes) : Bool
      read_up_to(buf) == buf.size
    end

    private def read_up_to(buf : Bytes) : Int32
      total = 0
      while total < buf.size
        n = @io.read(buf[total, buf.size - total])
        break if n == 0
        total += n
      end
      total
    end
  end

  def self.decode(io : IO, *, max_frames : Int32? = nil) : Decoded
    dec = Decoder.new(io)
    if (limit = max_frames) && (tf = dec.total_frames)
      raise Error.new("CAF exceeds max_frames limit (#{tf} > #{limit})") if tf > limit
    end
    samples = [] of Float32
    chunk = Slice(Float32).new(4096 * dec.channels)
    total_frames = 0_i64
    while (frames = dec.read(chunk)) > 0
      total_frames += frames
      if (limit = max_frames) && total_frames > limit
        raise Error.new("CAF exceeds max_frames limit (#{total_frames} > #{limit})")
      end
      samples.concat(chunk[0, frames * dec.channels])
    end
    slice = Slice(Float32).new(samples.size)
    slice.copy_from(samples.to_unsafe, samples.size) unless samples.empty?
    Decoded.new(slice, dec.sample_rate, dec.channels, dec.bits_per_sample)
  end

  def self.decode(bytes : Bytes, *, max_frames : Int32? = nil) : Decoded
    decode(IO::Memory.new(bytes, writeable: false), max_frames: max_frames)
  end
end
