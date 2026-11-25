# Changelog

One section per release, the one being worked on at the top. Every commit changes it: a line under
Changed for what someone would notice, a line under Decided for a choice whose reason isn't obvious.

## v0.1 (in progress)

### Changed

- Milestone 1, the engine skeleton: `zig build run -- sample.wav --bpm 150` loops a WAV in time
  through JACK, auto-connected to the default output, in a window with play/stop, BPM, a seekable
  playhead and peak meters. An offline backend renders the same engine for `zig build test`.

### Decided

- Loop boundaries are rounded from their exact musical position, never summed, so a fractional beat
  length doesn't drift.
- Source positions in a sample are computed from the frames since its trigger, never accumulated:
  the output is the same whatever the block size.
