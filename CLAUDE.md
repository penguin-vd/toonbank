# CLAUDE.md

**toonbank**: a personal, FL Studio-style DAW for Linux in Zig: raylib UI, JACK audio through PipeWire, own DSP,
VST 3, VST2 and CLAP plugins, our own plugins as CLAP. `ARCHITECTURE.md` is the source of truth (stack, threads, data
model, milestones); read it before changing anything structural. If something in it turns out wrong
or impractical, say so before deviating.

## Hard rules

- **Real-time rules on the audio thread.** `Engine.process`, the JACK process callback and everything
  they call never allocate, free, lock, do I/O, log, call raylib or wait. The other threads talk to
  them only through the SPSC queues in `src/engine/messages.zig`.
- **Never commit Image-Line content**: no FL projects, presets or samples. `~/Documents/Image-Line`
  is the owner's own work and for local testing only: read it, never write into it.
- **Permissive dependencies only, no GPL.** The project may go public. Vendored code and fonts sit
  in `vendor/` with their licence beside them.
- **No loose visual values in the UI.** Colours, corners, spacing, sizes and type styles live in
  `src/ui/theme.zig`; anything drawn twice becomes a component in `src/ui/components/`.
- **Offline render equals real time.** The engine's output must not depend on the block size;
  anything that ramps or ages counts frames, never blocks.
- **Don't play sound unasked.** Test with `zig build test`, the probe, or `--no-connect`.
- **Keep it simple.** No new dependencies, views or features beyond `ARCHITECTURE.md` without asking.

## Run

```sh
zig build run -- kick.wav snare.wav --bpm 140   # the app; each sample becomes a channel
zig build run -- --library DIR                  # the browser's folders for this run (repeatable)
zig build run -- song.toonbank --render out.wav # no window: render to WAV and report level and timing
zig build test                                  # headless tests: model, engine, DSP, decoding
zig build test -Dtest-vst3=DIR/Fx.vst3          # ... and the VST 3 host against a real plugin
zig build test -Dtest-vst2=DIR/Synth.so          # ... and the VST2 host against a real plugin
zig build probe                                 # the UI in a hidden window, no audio device
zig build probe -- --shot ui.png                # ... and keep a picture of it
zig build probe -- --size 980x480               # ... at another window size (this is the smallest)
zig build probe -- --plugins DIR                # ... and the plugin checks, with the VST 3s in DIR
zig build probe -- --load song.toonbank         # time opening a project and the UI's frames while it plays
zig build -Doptimize=safe                       # the build to actually use: a plain one is debug
scripts/setup.sh                                # once per clone: git's pre-commit (format, changelog, test, probe)
```

Never open a visible window: the owner tests the window on their own screen. Check the UI with the
probe, and add to it when a view or interaction is added.

Layout (`ARCHITECTURE.md` has the plan): `src/core.zig` is the headless core's root (`model/`,
`engine/`, `dsp/`, `io/`, `util/`, `backend/offline.zig`), which links neither JACK nor raylib.
`src/main.zig` is the executable: `backend/jack.zig` and `ui/`. `src/probe.zig` drives the same UI
with made-up input.

UI: `ui/app.zig` runs a frame; `ui/desktop.zig` holds the floating widgets and `ui/dock.zig` the
bar below them; each widget's content is a file in `ui/views/`. Layout is computed by pure functions
(`views.*.Row` and `Layout`, `dock.Layout`, `components/window.zig`), which the probe uses to click
things.
`ui/ui.zig` is the immediate-mode context: only the topmost layer under the mouse reacts.
`ui/dialogs.zig` is what lies over everything (project menu, save, open, unsaved changes).
`tests/` runs the engine through the offline backend.

Every change to the project goes through `App` (set `dirty`, or `setParams` / `setTempo`), which
is how it gets into the undo history (`model/history.zig`); a new field of the model also belongs
in `Project.clone`, `Project.sameContent` and `io/project_file.zig`.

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

- Interface: Focusrite Scarlett 2i2 2nd Gen, PipeWire's default sink, 48 kHz. PipeWire's default
  quantum is 1024 frames; toonbank asks for 256 (`"buffer"` in its config, through
  `PIPEWIRE_LATENCY`, which wins when set by hand).
- Settings are in `~/.config/toonbank/` (`src/io/config.zig`, `state.zig`), projects by default in
  `~/Documents/toonbank`. Both are the owner's: point `XDG_CONFIG_HOME` at a temporary folder
  when running the app. The probe keeps its projects and state in `.zig-cache/probe-projects`.
- Start-up without a window, up to a running JACK client: `env -u WAYLAND_DISPLAY DISPLAY=:99
  XDG_CONFIG_HOME=$(mktemp -d) zig-out/bin/toonbank --no-connect` (it ends with
  `error.NoWindow`).
- The desktop is Hyprland on Wayland; raylib runs through XWayland.

## Design

The look is designed on a Claude Design canvas before it is built (link in the owner's memory
notes): read it, comments too, before changing the UI's looks. Check results with the probe's
picture.

## Working style

- Follow the milestones in `ARCHITECTURE.md`, one step at a time. After each step: build, run the
  tests and the probe, and give a short summary of what works and what doesn't. Commit only when the
  owner says so.
- The owner speaks Dutch and English: answer in whichever they write in.

## Git

- Conventional prefixes: `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`. One line, no
  body, no trailers, never `Co-Authored-By`.
- Every commit updates `docs/changelog.md`.
