require "spec"
require "json"
require "../src/kino-aiff"

private class NonSeekableIO < IO
  def initialize(@inner : IO)
  end

  def read(slice : Bytes) : Int32
    @inner.read(slice)
  end

  def write(slice : Bytes) : Nil
    @inner.write(slice)
  end
end

private def correlation(a : Slice(Float32), b : Slice(Float32)) : Float64
  n = Math.min(a.size, b.size)
  return 0.0 if n == 0
  dot = 0.0
  na = 0.0
  nb = 0.0
  n.times do |idx|
    av = a[idx].to_f64
    bv = b[idx].to_f64
    dot += av * bv
    na += av * av
    nb += bv * bv
  end
  denom = Math.sqrt(na * nb)
  denom > 0.0 ? dot / denom : 0.0
end

describe Kino::AIFF do
  it "encodes and decodes 80-bit IEEE extended floats accurately" do
    [8_000.0, 22_050.0, 44_100.0, 48_000.0, 96_000.0, 192_000.0, 0.0].each do |rate|
      encoded = Kino::AIFF::IEEE80.encode(rate)
      Kino::AIFF::IEEE80.decode(encoded).should be_close(rate, 1e-6)
    end
  end

  it "round-trips AIFF & AIFF-C formats (PCM8/16/24/32, Float32, A-law, u-law)" do
    samples = Slice(Float32).new(960) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / 48_000.0) * 0.7).to_f32
    end

    [
      {Kino::AIFF::SampleFormat::PCM8, 0.02_f32},
      {Kino::AIFF::SampleFormat::PCM16, 1e-4_f32},
      {Kino::AIFF::SampleFormat::PCM24, 1e-6_f32},
      {Kino::AIFF::SampleFormat::PCM32, 1e-6_f32},
      {Kino::AIFF::SampleFormat::Float32, 1e-7_f32},
      {Kino::AIFF::SampleFormat::ALaw, 0.05_f32},
      {Kino::AIFF::SampleFormat::ULaw, 0.05_f32},
    ].each do |fmt, tol|
      io = IO::Memory.new
      Kino::AIFF.encode(io, samples, sample_rate: 48_000, channels: 2, format: fmt)
      io.rewind
      dec = Kino::AIFF.decode(io)
      dec.sample_rate.should eq(48_000)
      dec.channels.should eq(2)
      dec.frames.should eq(480)
      samples.size.times do |idx|
        (dec.samples[idx] - samples[idx]).abs.should be <= tol
      end
      correlation(samples, dec.samples).should be > 0.995
    end
  end

  it "supports seeking and non-seekable IO streaming for AIFF" do
    samples = Slice(Float32).new(40) { |idx| ((idx - 20) / 20.0).to_f32 }
    aiff = Kino::AIFF.encode(samples, sample_rate: 44_100, channels: 2, format: Kino::AIFF::SampleFormat::Float32)

    dec = Kino::AIFF::Decoder.new(IO::Memory.new(aiff, writeable: false))
    dec.total_frames.should eq(20)
    buf = Slice(Float32).new(8)
    dec.read(buf).should eq(4)
    buf[0].should be_close(-1.0_f32, 1e-6_f32)
    dec.seek(10_i64)
    dec.read(buf).should eq(4)
    buf[0].should be_close(0.0_f32, 1e-6_f32)

    non_seek = Kino::AIFF.decode(NonSeekableIO.new(IO::Memory.new(aiff, writeable: false)))
    non_seek.frames.should eq(20)
    non_seek.samples[0].should be_close(-1.0_f32, 1e-6_f32)
  end

  it "round-trips Apple CAF formats including non-seekable streaming and seeking" do
    samples = Slice(Float32).new(960) do |idx|
      channel = idx % 2
      frame = idx // 2
      freq = channel == 0 ? 330.0 : 523.25
      (Math.sin(2.0 * Math::PI * freq * frame / 44_100.0) * 0.7).to_f32
    end

    [
      {Kino::CAF::SampleFormat::PCM16, 1e-4_f32},
      {Kino::CAF::SampleFormat::PCM24, 1e-6_f32},
      {Kino::CAF::SampleFormat::Float32, 1e-7_f32},
      {Kino::CAF::SampleFormat::ALaw, 0.05_f32},
      {Kino::CAF::SampleFormat::ULaw, 0.05_f32},
    ].each do |fmt, tol|
      buf = IO::Memory.new
      enc = Kino::CAF::Encoder.new(NonSeekableIO.new(buf), sample_rate: 44_100, channels: 2, format: fmt)
      enc.write_interleaved(samples)
      enc.finish

      buf.rewind
      dec = Kino::CAF.decode(NonSeekableIO.new(buf))
      dec.sample_rate.should eq(44_100)
      dec.channels.should eq(2)
      dec.frames.should eq(480)
      samples.size.times do |idx|
        (dec.samples[idx] - samples[idx]).abs.should be <= tol
      end

      buf.rewind
      seeker = Kino::CAF::Decoder.new(buf)
      seeker.seek(100_i64)
      chunk = Slice(Float32).new(64)
      seeker.read(chunk).should eq(32)
      correlation(samples[200, 64], chunk).should be > 0.99
    end
  end

  it "cross-validates AIFF, AIFF-C, and CAF with ffmpeg/ffprobe" do
    ffmpeg = Process.find_executable("ffmpeg")
    ffprobe = Process.find_executable("ffprobe")
    next unless ffmpeg && ffprobe

    sr = 44_100
    frames = 4410
    stereo = Slice(Float32).new(frames * 2) do |idx|
      ch = idx % 2
      frame = idx // 2
      freq = ch == 0 ? 440.0 : 660.0
      (Math.sin(2.0 * Math::PI * freq * frame / sr) * 0.6).to_f32
    end

    # 1. Verify kino-aiff encoded AIFF & CAF pass ffprobe
    aiff_tmp = File.tempfile("kino-aiff-out", ".aiff")
    caf_tmp = File.tempfile("kino-caf-out", ".caf")
    begin
      File.open(aiff_tmp.path, "wb") { |io| Kino::AIFF.encode(io, stereo, sample_rate: sr, channels: 2) }
      File.open(caf_tmp.path, "wb") { |io| Kino::CAF.encode(io, stereo, sample_rate: sr, channels: 2, format: Kino::CAF::SampleFormat::Float32) }

      [aiff_tmp.path, caf_tmp.path].each do |path|
        stdout = IO::Memory.new
        status = Process.run(ffprobe, ["-v", "error", "-show_streams", "-of", "json", path], output: stdout, error: Process::Redirect::Close)
        status.success?.should be_true
        stream = JSON.parse(stdout.to_s)["streams"][0]
        stream["sample_rate"].as_s.should eq("44100")
        stream["channels"].as_i.should eq(2)
      end

      # 2. Decode ffmpeg-generated AIFF-C variants (sowt, fl32, ulaw, alaw) and CAF
      [
        {".aiff", "pcm_s16le"},
        {".aiff", "pcm_f32be"},
        {".aiff", "pcm_mulaw"},
        {".aiff", "pcm_alaw"},
      ].each do |ext, codec|
        out_tmp = File.tempfile("kino-aiff-ff", ext)
        begin
          status = Process.run(ffmpeg, ["-y", "-v", "error", "-i", aiff_tmp.path, "-c:a", codec, out_tmp.path], output: Process::Redirect::Close, error: Process::Redirect::Close)
          status.success?.should be_true
          dec = File.open(out_tmp.path, "rb") { |io| Kino::AIFF.decode(io) }
          dec.sample_rate.should eq(sr)
          dec.channels.should eq(2)
          dec.frames.should eq(frames)
          correlation(stereo, dec.samples).should be > 0.995
        ensure
          out_tmp.delete
        end
      end

      caf_ff = File.tempfile("kino-caf-ff", ".caf")
      begin
        status = Process.run(ffmpeg, ["-y", "-v", "error", "-i", aiff_tmp.path, "-c:a", "pcm_s24le", caf_ff.path], output: Process::Redirect::Close, error: Process::Redirect::Close)
        status.success?.should be_true
        dec = File.open(caf_ff.path, "rb") { |io| Kino::CAF.decode(io) }
        dec.sample_rate.should eq(sr)
        dec.channels.should eq(2)
        dec.frames.should eq(frames)
        correlation(stereo, dec.samples).should be > 0.9999
      ensure
        caf_ff.delete
      end
    ensure
      aiff_tmp.delete
      caf_tmp.delete
    end
  end
end
