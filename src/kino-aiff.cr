require "./kino-aiff/ieee80"
require "./kino-aiff/g711"
require "./kino-aiff/aiff_decoder"
require "./kino-aiff/aiff_encoder"
require "./kino-aiff/caf_decoder"
require "./kino-aiff/caf_encoder"

module Kino
  module AIFF
    VERSION = "0.1.0"

    class Error < Exception
    end

    enum SampleFormat
      PCM8
      PCM16
      PCM24
      PCM32
      Float32
      ALaw
      ULaw
    end

    struct Decoded
      getter samples : Slice(Float32)
      getter sample_rate : Int32
      getter channels : Int32
      getter bits_per_sample : Int32

      def initialize(@samples : Slice(Float32), @sample_rate : Int32, @channels : Int32, @bits_per_sample : Int32)
      end

      def frames : Int32
        @channels > 0 ? @samples.size // @channels : 0
      end
    end
  end

  module CAF
    alias Error = Kino::AIFF::Error
    alias SampleFormat = Kino::AIFF::SampleFormat
    alias Decoded = Kino::AIFF::Decoded
  end
end
