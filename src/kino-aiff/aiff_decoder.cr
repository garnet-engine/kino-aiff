module Kino::AIFF
  # Pure-Crystal streaming AIFF / AIFF-C decoder operating on any Crystal `IO`.
  # Supports big-endian & little-endian signed/unsigned PCM (8/16/24/32-bit),
  # IEEE Float32/Float64 (`fl32`, `fl64`), and G.711 mu-law/A-law (`ulaw`, `alaw`).
  class Decoder
    private enum Coding
      SignedBE
      SignedLE
      Unsigned8
      Float32BE
      Float64BE
      ULaw
      ALaw
    end

    getter sample_rate : Int32
    getter channels : Int32
    getter bits_per_sample : Int32
    getter total_frames : Int64?
    getter current_frame : Int64 = 0_i64

    @io : IO
    @coding : Coding = Coding::SignedBE
    @bytes_per_sample : Int32 = 2
    @frame_bytes : Int32 = 4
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
      raise ArgumentError.new("AIFF seek frame must be non-negative") if frame < 0
      offset = @data_offset || raise Error.new("Cannot seek non-seekable AIFF stream")
      clamped = if tf = @total_frames
                  frame > tf ? tf : frame
                else
                  frame
                end
      @io.pos = offset + clamped * @frame_bytes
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

      byte_len = (to_read * @frame_bytes).to_i
      @raw_buf = Bytes.new(byte_len) if @raw_buf.size < byte_len
      slice = @raw_buf[0, byte_len]
      actual = read_up_to(slice)
      frames_read = actual // @frame_bytes
      return 0 if frames_read <= 0

      decode_frames(slice[0, frames_read * @frame_bytes], buffer, frames_read)
      @current_frame += frames_read
      frames_read
    end

    private def parse_headers! : Nil
      header = Bytes.new(12)
      raise Error.new("Truncated AIFF header") unless read_exact(header)
      form_id = String.new(header[0, 4])
      form_type = String.new(header[8, 4])
      unless form_id == "FORM" && (form_type == "AIFF" || form_type == "AIFC")
        raise Error.new("Not an AIFF/AIFF-C stream")
      end

      is_aifc = form_type == "AIFC"
      found_comm = false
      found_ssnd = false
      comm_frames = 0_i64
      ssnd_payload_bytes = 0_i64
      chunk_hdr = Bytes.new(8)

      while read_exact(chunk_hdr)
        chunk_id = String.new(chunk_hdr[0, 4])
        chunk_size = IO::ByteFormat::BigEndian.decode(UInt32, chunk_hdr[4, 4]).to_i64

        case chunk_id
        when "COMM"
          comm_frames = parse_comm_chunk!(chunk_size, is_aifc)
          found_comm = true
        when "SSND"
          ssnd_payload_bytes = parse_ssnd_header!(chunk_size)
          found_ssnd = true
          break
        else
          skip_bytes(chunk_size + (chunk_size.odd? ? 1_i64 : 0_i64))
        end
      end

      raise Error.new("Missing AIFF COMM chunk") unless found_comm
      raise Error.new("Missing AIFF SSND chunk") unless found_ssnd
      @total_frames = compute_total_frames(comm_frames, ssnd_payload_bytes)
    end

    private def parse_comm_chunk!(chunk_size : Int64, is_aifc : Bool) : Int64
      be = IO::ByteFormat::BigEndian
      raise Error.new("Invalid AIFF COMM chunk size: #{chunk_size}") if chunk_size < 18 || chunk_size > 65_536
      comm = Bytes.new(chunk_size.to_i)
      raise Error.new("Truncated AIFF COMM chunk") unless read_exact(comm)

      @channels = be.decode(Int16, comm[0, 2]).to_i
      num_frames = be.decode(UInt32, comm[2, 4]).to_i64
      @bits_per_sample = be.decode(Int16, comm[6, 2]).to_i
      @sample_rate = IEEE80.decode(comm[8, 10]).round.to_i

      comp_type = is_aifc && chunk_size >= 22 ? String.new(comm[18, 4]) : "NONE"
      resolve_coding!(comp_type)
      skip_bytes(1_i64) if chunk_size.odd?
      num_frames
    end

    private def resolve_coding!(comp_type : String) : Nil
      raise Error.new("Unsupported AIFF channel count: #{@channels}") unless (1..16).includes?(@channels)
      raise Error.new("Invalid AIFF sample rate: #{@sample_rate}") unless @sample_rate > 0

      case comp_type
      when "NONE", "twos", "TWOS"
        @coding = Coding::SignedBE
        @bytes_per_sample = (@bits_per_sample + 7) // 8
        validate_pcm_depth!
      when "sowt", "SOWT"
        @coding = Coding::SignedLE
        @bytes_per_sample = (@bits_per_sample + 7) // 8
        validate_pcm_depth!
      when "raw ", "RAW "
        raise Error.new("Unsupported AIFF raw bit depth: #{@bits_per_sample}") unless @bits_per_sample == 8
        @coding = Coding::Unsigned8
        @bytes_per_sample = 1
      when "fl32", "FL32"
        @coding = Coding::Float32BE
        @bits_per_sample = 32
        @bytes_per_sample = 4
      when "fl64", "FL64"
        @coding = Coding::Float64BE
        @bits_per_sample = 64
        @bytes_per_sample = 8
      when "ulaw", "ULAW"
        @coding = Coding::ULaw
        @bits_per_sample = 8
        @bytes_per_sample = 1
      when "alaw", "ALAW"
        @coding = Coding::ALaw
        @bits_per_sample = 8
        @bytes_per_sample = 1
      else
        raise Error.new("Unsupported AIFF-C compression type: #{comp_type.inspect}")
      end
      @frame_bytes = @channels * @bytes_per_sample
    end

    private def validate_pcm_depth! : Nil
      unless {8, 16, 24, 32}.includes?(@bits_per_sample)
        raise Error.new("Unsupported AIFF PCM bit depth: #{@bits_per_sample}")
      end
    end

    private def parse_ssnd_header!(chunk_size : Int64) : Int64
      raise Error.new("Truncated AIFF SSND header") if chunk_size < 8
      ssnd_hdr = Bytes.new(8)
      raise Error.new("Truncated AIFF SSND header") unless read_exact(ssnd_hdr)
      offset = IO::ByteFormat::BigEndian.decode(UInt32, ssnd_hdr[0, 4]).to_i64
      skip_bytes(offset) if offset > 0
      @data_offset = current_io_pos
      Math.max(0_i64, chunk_size - 8 - offset)
    end

    private def compute_total_frames(comm_frames : Int64, ssnd_payload_bytes : Int64) : Int64?
      return if comm_frames == 0 && ssnd_payload_bytes == 0
      payload_frames = ssnd_payload_bytes // @frame_bytes
      if offset = @data_offset
        @io.seek(0, IO::Seek::End)
        avail = Math.max(0_i64, @io.pos.to_i64 - offset)
        @io.pos = offset
        avail_frames = avail // @frame_bytes
        declared = comm_frames > 0 ? Math.min(comm_frames, payload_frames) : payload_frames
        Math.min(declared, avail_frames)
      else
        comm_frames > 0 ? Math.min(comm_frames, payload_frames) : payload_frames
      end
    end

    private def decode_frames(src : Bytes, dst : Slice(Float32), frames : Int32) : Nil
      out_idx = 0
      frames.times do |frame_idx|
        frame_off = frame_idx * @frame_bytes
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
      when Coding::Unsigned8 then (src[off].to_i32 - 128) / 128.0_f32
      when Coding::Float32BE then decode_float32_be(src, off)
      when Coding::Float64BE then decode_float64_be(src, off)
      when Coding::ULaw      then ::Kino::PCM::G711.decode_ulaw(src[off])
      when Coding::ALaw      then ::Kino::PCM::G711.decode_alaw(src[off])
      else                        0.0_f32
      end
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

    private def decode_float32_be(src : Bytes, off : Int32) : Float32
      val = IO::ByteFormat::BigEndian.decode(Float32, src[off, 4])
      val.finite? ? val : 0.0_f32
    end

    private def decode_float64_be(src : Bytes, off : Int32) : Float32
      val = IO::ByteFormat::BigEndian.decode(Float64, src[off, 8])
      val.finite? ? val.to_f32 : 0.0_f32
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
        raise Error.new("Unexpected EOF while skipping AIFF chunk") if n == 0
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
      raise Error.new("AIFF exceeds max_frames limit (#{tf} > #{limit})") if tf > limit
    end
    samples = [] of Float32
    chunk = Slice(Float32).new(4096 * dec.channels)
    total_frames = 0_i64
    while (frames = dec.read(chunk)) > 0
      total_frames += frames
      if (limit = max_frames) && total_frames > limit
        raise Error.new("AIFF exceeds max_frames limit (#{total_frames} > #{limit})")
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
