# Changelog

One section per release, the one being worked on at the top. Every commit changes it: a line under
Changed for what someone would notice, a line under Decided for a choice whose reason isn't obvious.

## v0.1 (in progress)

### Changed

- Ready to go public: an MIT licence, a README with screenshots, and the private working notes (ARCHITECTURE.md, docs/handoff.md) kept out of the repo.

- Milestone 1, the engine skeleton: `zig build run -- sample.wav --bpm 150` loops a WAV in time
  through JACK, auto-connected to the default output, in a window with play/stop, BPM, a seekable
  playhead and peak meters. An offline backend renders the same engine for `zig build test`.
- Milestone 2, the channel rack: sampler channels with mute, pan, volume and pitch, 16-step
  patterns, and a tempo you can drag. A file browser auditions samples; double-click one or drag it
  into the rack (onto a channel to replace its sample). Samples decode on a worker thread.
  `zig build probe` drives the window's interactions without showing it.
- The app is called toonbank, with its design: the "Mono" look in Geist, a logo, widgets you can
  move, resize, close and reopen, a dock with tempo, position, patterns, transport, DSP load and
  meters, a search in the browser with a waveform of the last audition, and tooltips.
- Milestone 3, the piano roll and the playlist: draw, move, stretch and erase notes, with a
  velocity lane; place patterns as clips on 32 tracks, and play the arrangement in song mode.
  Notes have a pitch and an end; the playlist's ruler seeks; tracks mute.
- The browser shows the library: the folders listed in `~/.config/toonbank/config.json`
  (`--library` overrides it). It is a fixed panel on the left, open at the start with the channels;
  the other widgets open on top, in the middle of the room beside it, at their default size.
- Milestone 6, projects and undo: save, save as, open and new, from the menu on the logo or with
  Ctrl+S, Ctrl+Shift+S, Ctrl+O and Ctrl+N; unsaved changes are asked about, also on closing.
  Ctrl+Z and Ctrl+Y undo and redo. Which widgets were open is remembered.
- The window draws at the monitor's refresh rate (V-sync) instead of 60 fps; the meters' tooltip
  shows the frame rate.
- Piano roll, round 1: tools in the title bar (draw, paint, select, slice, erase, mute, with the usual
  letters), a selection box (also Ctrl+drag), moving and stretching the selection
  together, the arrows to move it (Shift: by bars and octaves), Ctrl+A, X, C, V and B and Delete,
  also from an Edit menu. Snap and channel are dropdowns (the playlist's snap too), a ruler moves
  the playhead, the velocity lane folds away, and the keyboard looks like one, with taller rows.
  The piano roll's snap goes from a bar to 1/64, with dotted and triplet values.
- Piano roll, round 2: the lane sets velocity, pan or fine pitch, picked on its bar, and a right
  drag puts them back; the other channels' notes show faintly behind the channel's own; Ctrl and
  the wheel over the keys zoom their height.
- Milestone 4, the mixer, round 1: a master and 32 inserts, each with a fader, pan, mute and
  stereo meters, in a Mixer widget opened from the dock. Channels play into an insert, chosen in
  the channels widget's new Routing view: a cable from each channel to its insert; Steps shows
  the steps as before. A new channel gets the first insert no channel uses. An insert takes the name and colour of the first channel in it. Projects
  are saved as version 3.
- Plugins follow the song: they are told the tempo, whether it plays, where the playhead is
  (in beats, and the bar it is in) and the loop it goes round, so arpeggiators, synced delays
  and LFOs keep time. VST 3 gets it as its process context, VST2 when it asks for the time.
- VST2 plugins, next to VST 3: Linux `.so` plugins in ~/.vst, /usr/lib/vst and
  /usr/local/lib/vst, and yabridge's bridges to Windows ones, as effects on inserts, as
  instruments for channels, with their parameters, their state in the project and their own
  window. The lists show which kind each plugin is. The scan looks into the plugin folders'
  folders too, which finds yabridge's VST 3 bridges in ~/.vst3/yabridge as well.
- `"wine"` in config.json names the Wine that yabridge starts Windows plugins with, for
  toonbank only: a build with 32-bit support (like Kron4ek's) runs 32-bit plugins such as
  MeowSynth and CamelCrusher, which Arch's WoW64-only Wine can't.
- The plugin tests give an instrument a few blocks before its first note, as the app does
  (Ramzoid's 808 Cooker ignores notes in its first two), and keep yabridge's log out of the
  test output. The probe's plugin checks work with a VST2 effect too.
- A plugin's window keeps the size its editor asks for, so a tiling window manager lets it
  float rather than stretch it. `zig build probe -- --plugins DIR --shot X.png --plugin-shots`
  keeps pictures of the plugins' windows, which it shows for a moment.
- A search above a plugin's parameters finds them by name.
- CLAP plugins, next to VST 3 and VST2: `.clap` files in ~/.clap, /usr/lib/clap and
  /usr/local/lib/clap, as effects and instruments, with their parameters, their state in the
  project, their own window, and the tempo and playhead. `zig build test -Dtest-clap=X.clap`
  tries one. Milestone 5 (.flp import) is dropped.
- The plugin scan runs in the background: the menus open at once and say when they are still
  looking for plugins.
- Toony EQ and Toony Comp get their own windows, as designed: the EQ's response curve with
  its three bands as points to drag (and the wheel for the peak's width); the Comp's curve
  with the live level on it, its gain reduction over the last seconds, and meters in, GR and
  out.
- The equalizer and compressor are our own CLAP plugins now, Toony EQ and Toony Comp, beside
  Toony Reverb under "Add effect" (built in). They sound as before; old projects open with
  them in place of the built-ins, their settings kept (file version 7).
- Plugins, embedded round 2: up to eight plugins open at once, each in a widget of its own
  (opening one that is open brings its widget to the front; a ninth takes the widget furthest
  back). A plugin that can take another size gets a corner to drag, and the widget follows
  the size it picks. A click on toonbank takes the keyboard back from a plugin that took it.
- A plugin's editor sits in toonbank now, not in a window of its own: an effect's name in the
  mixer, or a plugin channel's, opens the effect widget on it, sized to the editor, with the
  plugin's name, where it plays, an effect's on light, and Plugin and Parameters in its title
  bar. While a widget, menu or dialog lies over it, the widget shows a picture of it instead.
  The Window button is gone.
- Toony Reverb gets its own window (Window button), as designed: the room from above with
  its first reflections and tail, the echoes over time, and nine knobs (drag, Shift for fine,
  the wheel, double-click for the default). Its sound is new: reflections from a modelled
  room, a denser 16-line tail that moves slowly, highs that fade faster than lows, and Early,
  Low cut and Motion knobs.
- Toony Reverb, our first own plugin: size, decay, damping, pre-delay, width and mix, in
  "Add effect" as built in. Our own plugins are the Toony series. The Window button only
  shows for a plugin with a window of its own. It is a CLAP plugin, linked into toonbank, and `zig build` also makes
  `zig-out/clap/toonbank.clap` for other hosts.
- What is turned in a plugin's own window reaches its sound for every plugin, not only those
  that pass it on themselves, and a project with a plugin turned since saving asks to be saved.
- Plugins, round 3: their own windows. "Window" in the effect widget opens the plugin's own
  editor in a window beside toonbank's; the window manager's close button, the same button,
  or taking the plugin out closes it.
- Plugins, round 2: VST 3 instruments. "+ Add" in the channels' title bar lists them; a
  channel played by one has a plug for its icon, its notes and steps go to the plugin as
  events (with the channel's pitch), and its sound goes through the channel's volume and pan
  into its insert. A double click on its name shows its parameters in the effect widget. Saved
  with its state, like an effect.
- Plugins, round 1: VST 3 effects. "Add effect" lists the VST 3 plugins in ~/.vst3,
  /usr/lib/vst3 and /usr/local/lib/vst3 (or `--plugins DIR`) after the built-in effects; one
  runs on its insert like they do, its parameters listed in the effect widget as sliders with
  the plugin's own values. A saved project keeps the plugin's state; one that can't be found
  stays silent, its state kept. Projects are saved as version 6.
- Mixer, round 3: effects. Up to five per insert, before the fader: an Equalizer (low shelf,
  mid peak, high shelf) and a Compressor, our own DSP. Each has a light to bypass it, its name
  opens its knobs in a widget of their own, and a cross takes it out. Projects are saved as
  version 5.
- Mixer, round 2: sends. The panel beside the strips shows where the chosen insert sends its
  sound: each send a level to drag (double click for 0 dB) and a cross to take it away, and
  "Send to…" for another insert. The master is a send like any other. Projects are saved as
  version 4.
- Piano roll, round 3: quantize, strum, arpeggio, chop, glue, flip and randomize in the Edit
  menu, with Alt+Q, S, A, U, F, R and Ctrl+G. They work on the selection, or on every note.
- The browser is always open: no close button and no switch in the dock. The project last open
  opens again at the start, unless the command line names a project or samples.
- A step in the channel rack is a note on C5 in the piano roll, editable like any other. Projects
  are saved as version 2; version 1's steps open as notes in every bar they repeated in.
- `CLAUDE.md`, and doka's hooks: `scripts/setup.sh` turns on a pre-commit (format, changelog,
  tests, probe), and Claude Code formats the Zig files it edits.
- MIDI input, round 1: a controller plays the selected channel (the one the piano roll shows),
  sample or plugin, with velocity and the sustain pedal, and its keys light up in the piano
  roll. toonbank connects to every MIDI device, also one plugged in later; `"midi"` in
  config.json limits that to the devices whose name holds one of its words (`[]` for none).
  `--no-connect` leaves MIDI unconnected too.
- The pitch wheel and the mod wheel (and every other knob of a controller) reach plugin
  instruments: VST2 and CLAP as MIDI, VST 3 through the parameter the plugin maps them to.
  The pitch wheel bends a sample channel two semitones either way, smoothly, also the notes
  it already plays.
- VST 3 plugins get a list for the parameter changes they report: DPF plugins (Dragonfly,
  Wolf Shaper) asserted on every block without one.
- toonbank asks PipeWire for blocks of 256 frames (5.3 ms at 48 kHz) instead of its default
  1024 (21 ms), so a controller plays without a noticeable delay. `"buffer"` in config.json
  changes it (32 to 2048, or `null` for PipeWire's own); `PIPEWIRE_LATENCY` still wins.
- Render to WAV, from the project menu or Ctrl+R: the song or the current pattern, once
  through, in 16-bit, 24-bit or 32-bit float, into `Renders` in the projects folder. It rings
  out after the end (one-shot samples play on, plugins get their note-offs) until half a second
  is quiet, at most 30 s, or is cut at the end. A bar shows how far it is and Cancel stops it;
  then its length, its peak, and a warning when 16 or 24 bits clip. Playback stops meanwhile.
- The plugin list is kept between runs (`~/.cache/toonbank/plugins.json`): "Add effect" and
  "Add" show it at once, and the scan in the background only opens plugin files that are new
  or changed. "Rescan plugins" at the end of both lists opens them all again.
- `toonbank song.toonbank --render out.wav` renders a project without a window or a sound card
  (`--song`/`--pattern`, `--format 16|24|float`, `--cut`, `--block N`) and reports its length,
  peak, RMS and clipped samples, how fast it rendered, and how long the blocks and each plugin
  took against the time a sound card gives them.
- Fixed: a render whose two sides clipped on the same frame crashed while counting them
  (found by the first song Claude wrote as a project file).
- Plugins run on all cores: each block, the plugin instruments, and the mixer's inserts that don't
  feed each other, run side by side on real-time helper threads (a core each but one, seven on
  an 8-core CPU). A stress project of 64 channels (32 Surge XT) went from 68% to 22% of the
  block's time on average. `--render` takes `--threads N` and reports late blocks and when the
  worst was.
- `zig build probe -- --load FILE` opens a project in the hidden window and times the opening, its
  samples, and the UI's frames while it plays with every widget open. The 64-channel stress
  project opens in 1.7 s (its 32 Surge XT instances) and draws in 3.6 ms a frame, 4.8 at worst.
- Opening a project shows "Opening …" first, also at start: the window comes up before the last
  project opens, instead of after. Its plugins start on the UI thread (CLAP and VST 3 say so), so
  the window still waits while they do.
- Autosave: every minute, unsaved changes are copied to `autosave.toonbank` beside the config,
  never over the project's own file. If toonbank didn't close properly, the next start offers
  them back (Restore, under the project's name and unsaved, or Discard). Saving or a clean close
  throws the copy away.
- Settings (project menu, Ctrl+,): the library's folders, the projects' folder, plugin folders
  besides the standard ones (with Rescan), which MIDI inputs to listen to, the buffer, the
  helper threads and the Wine for yabridge. Each change is written to `config.json` at once;
  folders and MIDI inputs take effect while running, the buffer, threads and Wine at the next
  start. Folders are typed as paths and checked. MIDI inputs no longer wanted are disconnected.
- A UI round (designed on the canvas, page "UI-ronde"). The channels are one view: a mute light,
  pan, volume, pitch, the mixer insert as a dropdown, a button for a plugin's parameters and
  window, and a picture of the channel's notes that opens the piano roll. The Routing and Steps
  tabs, the cables and the step buttons are gone; steps are drawn in the piano roll.
- The dock is two groups: on the left the logo with the project's name (the project menu), stop
  and play, tempo and position, Song and the current pattern as tiles with a little picture of
  each (the lit one is what play plays; a click on the lit pattern shows all patterns as tiles,
  with a new one), and the snap. On the right the widget switches, as icons, and the meters.
- One snap for the playlist and the piano roll, in the dock, drawn as a ruler as fine as it,
  with all the piano roll's settings ("Off" is now "Free"); the wheel over it goes finer or
  coarser. It is no longer in the widgets' title bars.
- The playlist has the piano roll's tools: draw, paint (a row of clips), select (a box, Shift
  adds; the selection moves and stretches together), slice, erase and mute; and an Edit menu: cut,
  copy, paste, duplicate, select all, delete, make unique, fit to its pattern, select the
  pattern's clips, and insert or remove a bar at the playhead. Clips are tinted in their
  pattern's colour, a muted one fades, a selected one is ringed; every other four bars are a
  shade lighter. Tracks have a mute light and a name (double click). The pattern list shows
  each pattern's colour and how many clips play it.
- A play tool (Y) in the piano roll, as a playback tool: held down, it sounds the
  channel's notes under the mouse, each from when the mouse reaches it until it leaves, and draws
  a line where it plays. The notes go to the engine as a controller's keys, so the keyboard lights.
- The Song tile's picture is framed like the pattern's, so an empty playlist no longer leaves a
  gap before "Song". The piano roll's and playlist's title bars move the widget up to the close
  button: the room kept free there for controls was never used.
- Project files are version 8: clips can be muted and begin inside their pattern (a sliced
  clip's second half), and tracks keep their names. Older files open as before.
- Audio clips: a WAV dragged from the browser onto a playlist track becomes a clip there, on the
  snap, as long as the file, drawn as its waveform in its channel's colour. It plays through a
  channel of its own (the same file again, the same channel) and so through an insert of its
  own. In song mode it sounds from wherever the playhead is: after a seek, on play, mid-clip,
  and through edits while playing. Project files are version 9.
- A right click on a playlist track's light or name solos it; again, and all play. Ctrl and the
  wheel zoom the playlist out until a long recording fits (only every 4th, 16th, ... bar then
  has a line and a number), and over the track names make the tracks taller or lower.
- A click on the dock's position switches it between bars and beats and minutes and seconds.
- Right click menus. On a playlist clip: cut, copy, duplicate, delete, mute, split here, make
  unique, fit, and for an audio clip its gain back to 0 dB and its channel; the clip joins the
  selection's menu if it is part of it, else it alone is selected. On an empty place: paste
  here, select all, insert or remove a bar there. On a track's name: rename, mute, solo, select
  or delete its clips (the light still solos by right click). On a pattern in the list: open,
  duplicate, select its clips, delete. On a channel: piano roll, plugin, rename, solo,
  duplicate, delete. A right drag still erases clips; a right click no longer does.
- Audio clips have a gain of their own, -36 to +12 dB, after the clip's name: drag it up or
  down, double-click for 0 dB; a selected clip takes the selection's audio clips with it. The
  waveform is drawn at that level, and a playing clip moves to it without a click. Make unique
  gives the selected audio clips a channel of their own (the same sample, named "stem #2"), so
  their volume, pan and insert can differ. Project files are version 10.
- Audio clips fade in and out: under the mouse a clip shows a small grip at each top corner of
  its waveform, dragged sideways to set the fade (double-click for none); the fade is drawn as
  a wedge opening from the clip's end, with the waveform as it will sound. A cut leaves each
  half the fade at its own end. A clip's menu has Reverse (the piece it plays, turned round; an
  arrow pointing back shows before its name) and Normalize (its gain set by its loudest frame).
  The gain sits at the right end of the clip's title. All of it is in version 10 too.
- Clips trim by their left end as they stretch by their right, cutting into what they play; an
  audio clip goes no earlier than its sample begins. The mouse shows a clip's ends and its gain.
  The slice tool shows the line it would cut along, and cuts off the snap with Alt held. Edit
  has "Split at the playhead" (Ctrl+E): the selection, or every clip under it. A clip's title
  stays in view when its start is scrolled out.
- Channels can be renamed and copied, and patterns deleted, from their menus.
- A mouse cursor of toonbank's own, drawn with the icons' lines: a pointer, the two ways to
  drag (knobs, faders and a clip's gain up and down; sliders, a clip's ends and its fades
  sideways; on knobs and sliders only while held, so the mouse doesn't hide them), a bar over
  text fields, and in the playlist and the piano roll the tool in hand
  beside a small cross where it acts.
- Patterns and mixer inserts take names (Rename in their right click menus), shown wherever the
  pattern or the insert is; without one they stay "Pattern n" and their first channel's name.
  A right click on a mixer strip also resets its fader and pan; on a file in the browser it adds
  the file as a channel, places it on the playlist at the playhead, or puts it on the selected
  channel; on an empty place in the piano roll it opens the edit menu there (on a note it
  erases, as before).

- Scroll bars: thin ones beside whatever scrolls (the playlist's lanes and patterns, the piano
  roll, the mixer's inserts, the channels, the browser's files), in the margin already there.
  They show where the view is and drag it; nothing is drawn while everything fits.
- A part of the song can play round: Ctrl and a drag along the playlist's ruler set it (on the
  snap), Ctrl and a click play all of it again. The part is marked along the ruler and the
  rest of the lanes dimmed; the playhead, a seek and what plugins are told stay places in the
  song. A render is always of the whole song. Saved with the project.
- Colours to choose: "Colour…" in a channel's and a pattern's menu lists the palette, the
  first being the one it has by itself. Clips, notes, mixer strips and lists follow.
- A channel held by its name and dragged past another takes its place in the rack.
- A project remembers which widgets were open, where and how large, and opens that way; a file
  from before opens with the widgets as they are.
- The render dialog names a named pattern.
- The widgets lay themselves out: the playlist above, the others in a row below it, filling
  the room beside the browser, and again as one opens or closes or the window changes size.
  Moving or resizing one by hand ends that, and they stay where they are put; "Arrange the
  widgets" starts it again. A new project opens with the playlist and the channels. A project
  saved while they kept themselves so opens that way in any window.
- A channel with nothing in the pattern says so only under the mouse.
- F1, or "Keys and gestures" in the project menu, shows what isn't on a button: the keys, and
  what the mouse does where. "Arrange the widgets" there lays the open ones out beside the
  browser so that none covers another.
- A right click on the playlist's ruler: the playhead there, loop this bar, loop the selected
  clips, play all of it. A clip's menu lists only what that kind of clip can do. The colours to
  choose from are small squares, the mixer's mutes the same round lights as everywhere else,
  and the pointer has its tail.
- An audio clip cut shorter than its sample, with no fade out, ended in a division by zero. The
  NaN stayed in every effect after it (an EQ, the reverb, a limiter) and the mix went silent
  or stuck. It ends in silence now.
- The computer keyboard plays notes, as in FL Studio: a switch in the dock makes Q to ] (sharps on
  the numbers) play from middle C and Z to / the octave below, on the channel the piano roll
  shows. While it is on, the tool letters are notes; it is remembered between runs.
- A worker thread late from one job could claim a task of the next by that job's count: an insert
  then ran through its effects twice, or the mixer read past its layer and crashed ("index out of
  bounds" in `mixer.zig`), most often on a busy machine. A job's task count now sits in the same
  atomic word as its generation, so a claim is always checked against one job.

### Decided

- The widgets fill the room by themselves, where they used to open in the middle at a size of
  their own: on a large screen that left the playlist a small window in an empty desktop (seen
  with a 30-channel project on the owner's screen, 2026-12-03). In a window too small for
  their smallest sizes they overlap, as they must.
- The part that plays round is compiled as a graph of its own, counted from its start
  (`RenderGraph.start_tick`), not a loop inside the whole song's graph: the engine keeps its one
  kind of loop, and clips cut by the part's ends start inside themselves as sliced ones do.
- Where the widgets are is saved in the project but is not its content: moving one neither marks
  the project unsaved nor makes a step to undo.
- A chosen colour is a place in the palette, not a colour: it follows the palette if that changes.
- The cursors are real ones, made through raylib's GLFW from pictures drawn at start, and not
  drawn in the frame: a drawn cursor trails the mouse by a frame, and wouldn't show over a
  plugin's own window.
- In the piano roll a right click on a note still erases it at once: that is its fastest edit.
  Only where there is no note does the click open a menu.
- A right click in the playlist's lanes opens a menu and no longer erases the clip under it: the
  menus needed the click, and erasing kept the drag (and the erase tool, and Delete).
- An audio clip's gain travels as its event's velocity, and is not part of what makes a playing
  clip the same clip in the next graph: a voice keeps playing and ramps to the new gain over the
  usual fade's frames, where a restart would be heard on every pixel of a drag.
- A reversed clip reads the same sample from its end: no second copy of the audio is kept, and
  the clip's offset counts from that end. Fades are straight lines in level, counted in frames
  from the clip's start, so a clip the playhead lands inside of is where it would have been.
- The channels drop step drawing (the owner never used it for that); the model's steps stay, as
  one-shot notes, so older projects play the same. The insert dropdown replaces the cables: the
  cables only showed the routing, changing it took two clicks in two places.
- The snap is not saved, as before, and starts at 1/16, which the piano roll needs most; the
  playlist then places clips on steps until it is set to bars.
- An audio clip is a channel with clips,, so each stem gets the channel's knobs
  and a mixer insert without anything new. The engine "chases" clips the playhead lands inside
  of, starting them where they would have been with a short fade in; a clip unchanged by an
  edit plays on. Files are decoded whole into memory, as samples are; streaming waits until
  that is too much.
- Settings has no Apply or Cancel: each change is saved as it is made, with Done to close, as
  designed. Folders are typed rather than picked in a folder browser of our own; the threads
  wait for a restart, since changing them while the audio runs would mean stopping it.
- Helper threads add nothing of their own to the sound: each plugin or insert writes into its
  own buffer and the audio thread sums them in a fixed order, so a render is bit-identical with
  any number of threads (tested). The audio thread spins for its helpers, an exception to
  "never wait" now written in `ARCHITECTURE.md`. What still spikes in the stress project is
  Surge XT itself: every new voice makes a `std::random_device`, which asks the CPU's one
  hardware random generator, so 32 Surges starting a note together queue there whatever the
  threads.
- Plugins are run through `Plugin.run`, which times them only when `profile` is set: by
  `--render` alone, so the app's audio thread never reads the clock. The report's times are
  this machine's, rendered faster than real time, so they compare plugins and blocks rather
  than promise what JACK will see.
- A plugin file counts as unchanged by its size and change time; for a VST 3 bundle those of
  the library inside, as the bundle's folder keeps its time when the library is replaced. A
  file that failed to describe is kept as holding nothing, so a crashing plugin doesn't cost
  every start a minute; "Rescan plugins" tries it again. The cache lives in `~/.cache`, not
  beside the config: it can be thrown away.
- A render plays the project's own plugins on a thread of its own, not copies: the live
  engine is told to hold (`Command.hold`; it lets its notes go, answers `held`, then plays
  nothing and reaches into no plugin until `unhold`). Every plugin is reset (switched off and
  on) before, so playback's tails don't leak in, and after. The file is the engine's output
  at any block size, the same samples as playback (tested with Toony Reverb on the master),
  and replaces an old one only once complete. 16 bits are dithered from a fixed seed, so a
  render is repeatable.
- A bend changes a voice's speed from that frame on, its place in the sample counted from
  there: no jump, and the same at any block size. A CLAP plugin of only CLAP notes gets no
  wheels (they'd have to become its own parameters); one that takes MIDI too gets them as MIDI.
- A controller's notes go straight into the engine on their frame within JACK's block, not
  through the UI, and the engine splits its block there: no added latency, and the offline
  render plays them the same at any block size. Every MIDI channel counts (omni)
  by default. The pedal is kept by the engine, so it holds plugin instruments too. Stop and
  seek leave keys held on a controller sounding.
- VST2's C ABI is declared by hand in `plugin/vst2.zig`: Steinberg's VST2 SDK is no longer
  licensed and the free stand-ins (VeSTige) are GPL. "VST" is Steinberg's mark: to look at
  again before the repo goes public.
- toonbank starts itself again at once with `GLIBC_TUNABLES=glibc.rtld.execstack=2`: old VST2
  plugins (RaveGenerator2) ask for an executable stack, which glibc 2.41 and later refuses to
  load unless the program is told so at its start.
- Plugins are described for the lists by `toonbank --describe PATH`, in a process of its own
  (VST2 since it came; VST 3 and CLAP too since the scan left the UI thread): yabridge ends the
  whole process when its Wine host won't start, and a plugin that crashes then only leaves
  the list. The scan is a thread of its own rather than the sample loader, so a slow plugin
  never holds up a sample.
- A CLAP plugin is named in a project by its file and the first 16 bytes of the SHA-256 of its
  id, like a VST 3 class id, so projects need no new file version.
- All of our own plugins are to be CLAP, the EQ and compressor too (owner, 2026-11-26). They
  live in `src/plugins` rather than a `plugins/` beside `src`, since a Zig module can't import
  beyond its root's folder and they share `src/dsp`. One `.clap` holds them all.
- The reverb is a feedback delay network of sixteen lines (Hadamard mixing, an allpass and a
  high shelf in each, gains from the decay time, lengths moving slowly) after a pre-delay and
  allpass diffusers, beside early reflections from image sources of a shoebox room (up to
  three bounces, with a delay between the ears) smoothed by six allpasses. Measured against
  Dragonfly Hall: as dense, less ringing (Householder mixing and shorter lines rang, and the
  reflections fed into the tail coloured it like a comb). Every knob glides per sample, so it
  renders the same whatever the block size.
- With the EQ and compressor moved onto the plugin framework, `engine/effect.zig` knows only
  plugins; an old project's "eq" or "compressor" becomes the plugin's state (`stateOf`) as it
  is read.
- A plugin of ours can give its window levels from the audio thread (`meter_count`,
  `readMeters`): the highest since the last read, kept as atomic f32 bits and raised with a
  fetch-max, so no lock and no missed peak. What every Toony window shares (header, knob row)
  is in `plugins/view.zig`.
- Our plugins draw their own windows in software (`src/plugins/gui`: shapes from distance
  fields, Geist through stb_truetype) and show them in X11, loading libX11 only when a window
  opens: the same window in toonbank and in other hosts, so ours get nothing external plugins
  don't (owner, 2026-11-26). Knob moves reach the host as parameter events with gestures.
  A slow parameter (decay, damping) moves by ratio: the host sees a 0-to-1 position.
- Closing a yabridge plugin's editor no longer ends toonbank: such an editor takes the window
  it was given with it, and an X error about it is now ignored. An editor opens where its
  widget is, rather than in the corner and moved there, as yabridge tells Wine the place once.
- While a plugin's editor is called, no OpenGL context is current, and raylib's comes back
  after: Zyn-Fusion (ZynAddSubFX's editor) draws with OpenGL on the UI thread, left its own
  context current (toonbank drew nothing), and deleted its textures and buffers as it closed in
  raylib's context, where the same numbers are toonbank's fonts and vertex buffers.
- yabridge's Windows plugins run under Wine Staging 9.21 here (`"wine"` in config.json): under
  11.22 their editors took no mouse clicks, with yabridge 5.1.1, which was tested on 9.19.
- The plugin widgets are eight fixed ids in the desktop's `WindowId` (`effect_0` to
  `effect_7`), not a list of their own, so they layer, move and close like any widget.
- Plugins' editors embed in an X11 child of raylib's window, laid over the effect widget
  (owner, 2026-11-26: the windows beside toonbank's felt apart from it). A child always lies
  over what raylib draws, so while something covers it, it is taken off the screen and the
  widget draws a picture taken as it went; a meter in it stands still meanwhile.
- Undo keeps copies of the model rather than a list of commands: every edit, present and future,
  is undoable without code of its own, and a drag or stroke is one step.
- Saving and undo (milestone 6) came before the mixer and the .flp import.

- A pattern's notes set its length, in whole bars. A step is a one-shot note: it plays its whole
  sample, while a drawn note ends where it ends; stretching a step makes it a note that ends.
  Steps no longer repeat over a longer pattern.
- The piano roll's selection is a flag on each note, left out of saving and of comparing
  projects: it follows the notes through every edit and undo without bookkeeping of its own.
- No scale highlighting or chord stamps in the piano roll: the owner doesn't use them.
- A widget opens at its default size each time, rather than as it was last resized: simpler, and
  the owner didn't need it.
- The mixer is mixed in pieces of at most 256 frames, a bus per insert, so it needs no memory
  of its own on the audio thread and stays the same whatever the block size.
- A plugin's editor gets a plain X11 window of its own (through XWayland on Wayland), on a
  display connection beside raylib's; toonbank turns the plugins' timers and file handlers
  every frame. The probe makes these windows without showing them.
- A plugin's note always ends: a step on a plugin channel lasts its step, where a sample's
  plays whole. Clicking a plugin channel's name selects it without a sound, as a note held by
  hand would play on.
- Plugins are VST 3 first, CLAP later: the VST 3 SDK is MIT since 3.8 (October 2025), and it is
  what most Linux plugins and yabridge offer. We host it through Steinberg's C header alone
  (`vendor/vst3_c_api`), no C++ SDK. Plugin parameters aren't in the undo history: the plugin
  keeps them, as its state.
- The built-in effects are a kind in a tagged union rather than behind a vtable: preallocated
  and without pointers on the audio thread. Their shape (parameters by index, stereo in place)
  follows the processor interface, so a CLAP plugin joins as another kind in milestone 7.
- An effect's knobs take effect at the next block, without smoothing: the same in real time and
  offline. Fast EQ sweeps may zipper; smoothing that counts frames can come later.
- Sends come before the effect slots: without effects to put in them, slots would be a mock-up.
  A send that would make a loop isn't offered; the engine mixes each insert before those it
  sends to.
- Inserts have no names of their own yet: one is named after the first channel playing into it.
  Fader travel follows the cube root of the volume, 0 dB at four fifths, up to about +6 dB.
- The Edit menu's tools act at once, measured by the snap (quantize, chop, arpeggio), rather than
  through a dialog of settings: with undo, trying one costs nothing. Randomize
  loosens velocity and timing a little rather than making up notes.
- The piano roll's lane has no Release yet, though the design shows one: the sampler has no
  release per note to set.
- Widgets are refined one at a time, when they start to matter; the playlist's tools and colours
  wait for their own round.
- Keys are named so that 60, where a sample plays at its own pitch, is C5.
- When a pattern or song changes length during playback, ticks keep counting and the loop gets a
  new origin, so sounding notes keep their ends and the playhead its place.

- The UI draws on a multisampled window, and Geist's advances are rounded to the nearest pixel,
  because raylib cuts them down and cramps small text.
- Only the widgets that work are in the dock; playlist, piano roll and mixer arrive with their
  milestones rather than as empty mock-ups.

- Note times are converted from their tick through one tempo anchor, never summed, so a fractional
  beat length doesn't drift, and a tempo change plays every step exactly once.
- Source positions in a sample are computed from the frames since its trigger, never accumulated:
  the output is the same whatever the block size.
- A channel keeps a numbered slot for life. Voices and knob changes go by slot, so they survive a
  graph swap; a replaced graph is handed back only when no fading voice still plays its samples.
- A channel starts at -6 dB: there is no master volume until the mixer.
