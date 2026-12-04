# kino-aiff

Pure-Crystal streaming AIFF, AIFF-C, and Apple Core Audio Format (`caff`) audio encoder and decoder operating directly on Crystal `IO` streams.

## Features

- Zero C or FFmpeg runtime dependencies
- Streaming `IO` encode & decode (seekable and non-seekable streams)
- AIFF / AIFF-C: signed/unsigned big- and little-endian PCM (8/16/24/32-bit), IEEE Float32/Float64 (`fl32`/`fl64`), G.711 A-law / u-law, exact 80-bit IEEE extended sample rate codec
- Apple CAF (`caff`): big/little-endian PCM, Float32/Float64, A-law / u-law, unknown-length streaming chunks

G.711 companding is shared through the standalone `kino-pcm` shard.
Use `Kino::PCM::G711` for direct sample companding. Neither this shard nor
`kino-pcm` depends on the all-format `kino` facade.
