# toonbank

A personal digital audio workstation for Linux, written in Zig. Patterns, a playlist, a piano roll,
a mixer with inserts, audio clips, and hosting for VST 3, VST2 and CLAP plugins.

![The playlist and channels](docs/img/ui.png)

![The piano roll](docs/img/ui-piano.png)

![The mixer](docs/img/ui-mixer.png)

## What it is

- UI in [raylib](https://www.raylib.com), audio through JACK (PipeWire's `pipewire-jack` works)
- Its own DSP and engine; the engine renders offline to the same output as in real time
- Hosts VST 3, VST2 and CLAP plugins; its own effects (such as a reverb) are CLAP plugins
- Projects are saved as `.toonbank` files; undo/redo throughout

This is a hobby project, built for my own use. It is not finished and not meant as a product.
Expect rough edges.

## Build and run

Needs [Zig](https://ziglang.org) 0.17.1 and, on Arch, `pipewire-jack`, `libglvnd`, `libx11`,
`libxrandr`, `libxinerama`, `libxi` and `libxcursor`.

```sh
zig build -Doptimize=safe
zig build run -- kick.wav snare.wav --bpm 140   # each sample becomes a channel
zig build run -- song.toonbank --render out.wav # no window: render to a WAV file
zig build test                                  # headless tests
zig build probe                                 # the UI in a hidden window, no audio device
```

## Licence

MIT, see `LICENSE`. Vendored code and fonts in `vendor/` keep their own licences.

toonbank is an independent project and is not affiliated with or endorsed by any other DAW's maker.
