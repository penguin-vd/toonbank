# CLAUDE.md

A personal, FL Studio-style DAW for Linux in Zig: raylib UI, JACK audio through PipeWire, own DSP,
later CLAP plugins and `.flp` import. `ARCHITECTURE.md` is the source of truth (stack, threads, data
model, milestones); read it before changing anything structural. If something in it turns out wrong
or impractical, say so before deviating.

## Hard rules

- **Real-time rules on the audio thread.** `Engine.process`, the JACK process callback and everything
  they call never allocate, free, lock, do I/O, log, call raylib or wait. The other threads talk to
  them only through the SPSC queues in `src/engine/messages.zig`.
- **Never commit Image-Line content**: no FL projects, presets or samples. `~/Documents/Image-Line`
  is the owner's own work and for local testing only: read it, never write into it.
- **Permissive dependencies only, no GPL.** The project may go public. Vendored code sits in
  `vendor/` with its licence beside it.
- **Offline render equals real time.** The engine's output must not depend on the block size;
  anything that ramps or ages counts frames, never blocks.
- **Don't play sound unasked.** Test with `zig build test`, the probe, or `--no-connect`.
- **Keep it simple.** No new dependencies, views or features beyond `ARCHITECTURE.md` without asking.

## Run

```sh
zig build run -- kick.wav snare.wav --bpm 140   # the DAW; each sample becomes a channel
zig build run -- --browse DIR                   # empty rack, the browser opened in DIR
zig build test                                  # headless tests: model, engine, DSP, decoding
zig build probe                                 # the UI in a hidden window, no audio device
zig build probe -- --shot ui.png                # ... and keep a picture of it
zig build -Doptimize=safe                       # the build to actually use: a plain one is debug
scripts/setup.sh                                # once per clone: git's pre-commit (format, changelog, test, probe)
```

Never open a visible window: the owner tests the window on their own screen. Check the UI with the
probe, and add to it when a view or interaction is added.

Layout (`ARCHITECTURE.md` has the plan): `src/daw.zig` is the headless core's root (`model/`,
`engine/`, `dsp/`, `io/`, `util/`, `backend/offline.zig`), which links neither JACK nor raylib.
`src/main.zig` is the executable: `backend/jack.zig` and `ui/`. `src/probe.zig` drives the same UI
with made-up input. `tests/` runs the engine through the offline backend.

## Zig setup

- Zig 0.17.1. Follow `../oubliette` for everything Zig (the pinned version, `build.zig` /
  `build.zig.zon`, raylib-zig, formatting, testing); read it for conventions, never modify it.
- AI tools often write older Zig syntax. When the compiler disagrees, trust the compiler and the
  pinned version's std library source.
- C comes in through the build system: JACK and dr_wav via `addTranslateC`. Linking uses LLVM and
  LLD, because Zig's linker rejects GCC 16's `crt1.o`.

## System dependencies (Arch names)

`pipewire-jack` (libjack and `jack/jack.h`), `libglvnd`, `libx11`, `libxrandr`, `libxinerama`,
`libxi`, `libxcursor`

## Machine notes

- Interface: Focusrite Scarlett 2i2 2nd Gen, PipeWire's default sink, 48 kHz. The default quantum is
  1024 frames; `PIPEWIRE_LATENCY=256/48000` in front of the command asks for less.
- Start-up without a window, up to a running JACK client: `env -u WAYLAND_DISPLAY DISPLAY=:99
  zig-out/bin/daw --no-connect` (it ends with `error.NoWindow`).
- The desktop is Hyprland on Wayland; raylib runs through XWayland.

## Working style

- Follow the milestones in `ARCHITECTURE.md`, one step at a time. After each step: build, run the
  tests and the probe, and give a short summary of what works and what doesn't. Commit only when the
  owner says so.
- The owner speaks Dutch and English: answer in whichever they write in.

## Git

- Conventional prefixes: `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`. One line, no
  body, no trailers, never `Co-Authored-By`.
- Every commit updates `docs/changelog.md`.
