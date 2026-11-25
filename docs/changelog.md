# Changelog

One section per release, the one being worked on at the top. Every commit changes it: a line under
Changed for what someone would notice, a line under Decided for a choice whose reason isn't obvious.

## v0.1 (in progress)

### Changed

- Milestone 1, the engine skeleton: `zig build run -- sample.wav --bpm 150` loops a WAV in time
  through JACK, auto-connected to the default output, in a window with play/stop, BPM, a seekable
  playhead and peak meters. An offline backend renders the same engine for `zig build test`.
- Milestone 2, the channel rack: sampler channels with mute, pan, volume and pitch, 16-step
  patterns, and a tempo you can drag. A file browser auditions samples; double-click one or drag it
  into the rack (onto a channel to replace its sample). Samples decode on a worker thread.
  `zig build probe` drives the window's interactions without showing it.
- `CLAUDE.md`, and doka's hooks: `scripts/setup.sh` turns on a pre-commit (format, changelog,
  tests, probe), and Claude Code formats the Zig files it edits.

### Decided

- Note times are converted from their tick through one tempo anchor, never summed, so a fractional
  beat length doesn't drift, and a tempo change plays every step exactly once.
- Source positions in a sample are computed from the frames since its trigger, never accumulated:
  the output is the same whatever the block size.
- A channel keeps a numbered slot for life. Voices and knob changes go by slot, so they survive a
  graph swap; a replaced graph is handed back only when no fading voice still plays its samples.
- A channel starts at -6 dB: there is no master volume until the mixer.
