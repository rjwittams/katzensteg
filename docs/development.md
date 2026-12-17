# Development

## Toolchain

Use Zig 0.16.0.

```sh
zig version
```

`build.zig.zon` pins the libxev fork at an immutable commit. Its
`darwin-tty-readiness` branch carries the kqueue terminal-readiness patch on top
of upstream Zig 0.16 support. Install system dependencies through the host OS
package manager.

Common dependencies:

- SDL2 development headers and libraries
- SDL3 development headers and libraries
- libyuv on Linux
- Vulkan loader and headers when working on Vulkan capture

## Build

```sh
zig build
```

To skip Vulkan while bringing up a machine:

```sh
zig build -Dvulkan=false
```

This is diagnostic-only. Once Vulkan dependencies are available, switch back to
the default `zig build` and `zig build test` before relying on the result.

## Tests

Run Zig unit tests:

```sh
zig build test
```

Run Python regression helpers:

```sh
python3 -m unittest discover -s scripts/katzensteg -p 'test_*.py'
```

For broader local verification:

```sh
zig build
zig build test
python3 -m unittest discover -s scripts/katzensteg -p 'test_*.py'
scripts/katzensteg/bootstrap_external_projects.py --doctor-only --root ~/dev
```

### Capture CPU benchmark

`benchmark_capture.py` launches a fixed SDL2 workload through the normal
launcher on an isolated PTY. It draws 3,000 small rectangles per frame for
120 frames, using the SDL dummy driver and file uploads at 320×240 pixels.

```sh
python3 scripts/katzensteg/benchmark_capture.py
```

Compare `cpu_ms_per_frame` across the three runs before and after a change,
using the same build mode. Process CPU includes the replay worker. The script
checks that every submitted frame was uploaded, so dropping frames cannot
produce a misleading improvement. `--frames`, `--rectangles`, and `--runs`
adjust the workload; `--build-prefix` selects an isolated build's `bin` and
`lib` directories. Timing is diagnostic, not a CI threshold. This measures
capture and presentation overhead, not terminal-emulator CPU or GPU readback.

## Runtime I/O

Standalone programs use the I/O capability supplied by `std.process.Init`.
The injected runtime and its logger each own a static `std.Io.Threaded` backend
initialized with `init_single_threaded`. These backends do not install SIGIO or
SIGPIPE handlers, allocate a worker pool, or support asynchronous tasks. The
runtime still uses its existing OS threads; the desktop WM still uses libxev.

`src/platform/` keeps file and directory operations attached to an explicit I/O
capability. Raw descriptor operations preserve `WouldBlock` so the existing
transport queues retain control of backpressure. Mutexes and conditions use
pthread primitives (SRWLOCK and condition variables on Windows), including
timed condition waits. Owners destroy these objects after their users have
stopped. `platform.terminal` owns raw terminal mode and window size, and
`platform.shm` owns Kitty `t=s` shared-memory objects; programs call these
rather than termios, `ioctl` or `shm_open` directly.

`test_injected_io.py` loads the core library into an ordinary C process and
checks that startup, threaded logging, and shutdown preserve the application's
SIGIO and SIGPIPE handlers. Runtime logging is file-only: the first successful
open truncates a previous process's PID file, and reopening after the last
logger closes resumes at EOF. SDL preload/dynapi libraries link the sibling
core library and forward complete lines and logger retain/release calls to it;
the core owns the file handle, mutex, and truncate-once state. This ownership
also holds when SDL and Vulkan load their libraries privately. Hosts keep a
local logger in their own process. `test_runtime_log.py` exercises stale files,
reopening, both library load orders, and concurrent writers through that ABI.
`test_embed_render_batches.py` covers SDL2 and SDL3
with both synchronous composition and queued replay.

## Audio probes

`katzensteg-audio-probe` (SDL2) and `katzensteg-audio-probe-sdl3` play a
440 Hz sine at half of full scale, 48 kHz stereo, through one SDL audio model
chosen by argument, then exit. The `probe.audio.*` profiles in
`profiles/probes.json` select the model:

| Profile | SDL | Model |
| --- | --- | --- |
| `probe.audio.callback` | SDL2 | `SDL_OpenAudioDevice` with an app callback |
| `probe.audio.queue` | SDL2 | `SDL_QueueAudio`, paced on `SDL_GetQueuedAudioSize` |
| `probe.audio.legacy` | SDL2 | `SDL_OpenAudio` (device 1) with an app callback |
| `probe.audio.reopen` | SDL2 | callback, closed halfway and reopened with half the buffer |
| `probe.audio.sdl3.bound` | SDL3 | `SDL_OpenAudioDevice` with a bound `SDL_AudioStream` |
| `probe.audio.sdl3.devstream` | SDL3 | `SDL_OpenAudioDeviceStream`, fed with `SDL_PutAudioStreamData` |
| `probe.audio.sdl3.devstream_callback` | SDL3 | `SDL_OpenAudioDeviceStream` with a get callback |
| `probe.audio.sdl3.reopen` | SDL3 | bound stream, closed halfway and reopened with half the buffer |
| `probe.audio.sdl3.app_postmix` | SDL3 | bound stream, with the app's own postmix callback |

`test_audio_probes.py` runs every profile through the launcher with SDL's
`disk` audio driver and checks the written file for the tone's frequency, RMS,
peak, purity and continuity (`audio_tone_analysis.py`, no numpy). A reopen
writes its second half to `<file>.seg2`, because reopening the disk device
truncates the file. It also checks with `--dry-run` that each profile injects
the matching SDL adapter. Without the disk variables a profile plays the tone
on the default audio device; to inspect a disk run by hand:

```sh
SDL_AUDIODRIVER=disk SDL_AUDIO_DRIVER=disk \
SDL_DISKAUDIOFILE=/tmp/tone.raw SDL_AUDIO_DISK_OUTPUT_FILE=/tmp/tone.raw \
  ./zig-out/bin/katzensteg probe.audio.queue
python3 scripts/katzensteg/audio_tone_analysis.py /tmp/tone.raw
```

The profiles run through Katzensteg's audio model (see "Audio" in
`docs/architecture.md`); at the default volume the device plays the app's
samples unchanged, so these checks hold with interception on.

`test_sdl2_audio_model.py` checks the SDL2 pipeline itself on the same
probes. It sets `KATZENSTEG_AUDIO_TAP_FILE` so the preload records the audio
tap (`<base>.<sequence>.raw` and `.times`, written when each stream closes)
and checks that the tap is the tone and appears byte for byte in the disk
output at unity gain, that `KATZENSTEG_AUDIO_VOLUME=0` silences the disk file
but not the tap, that the tap's block times follow the device period, and
that a close and reopen produces a second tapped stream. It repeats the
gain-0 and reopen checks through `SDL_DYNAMIC_API`. With
`KATZENSTEG_AUDIO_DEVICE=virtual`, through preload and `SDL_DYNAMIC_API`, it
checks that no disk file is written and that the tap's fitted block period is
within 0.2% of nominal in each segment between discontinuities (the tap marks
them in bit 63 of a block time); `test_sdl3_audio_model.py` repeats those checks on
the SDL3 probes, where SDL's paused disk device writes only silence. To run
the SDL2 checks on sdl2-compat as well, point `KS_SDL2_COMPAT_LIBRARY_PATH` at sdl2-compat and its SDL3, for
example the research build from `docs/research/sdl-audio-probes.md`:

```sh
KS_SDL2_COMPAT_LIBRARY_PATH=$WORK/prefix/compat/lib:$WORK/prefix/sdl3/lib \
  python3 scripts/katzensteg/test_sdl2_audio_model.py
```

`test_sdl3_audio_model.py` runs the same tap, gain-0 and reopen checks on the
SDL3 probes, through preload and `SDL3_DYNAMIC_API`, and checks that
`probe.audio.sdl3.app_postmix`'s own postmix still runs.

## Windows

The launcher, the SDL2 and SDL3 runtime libraries, the SDL probes, the Vulkan
capture layer and the standalone termscene programs build on Windows. The
desktop WM, hosted destinations (`--embed-jsonl`, `KATZENSTEG_TARGET`) and luchs
do not.

Link against the official SDL development packages (`SDL2-devel-<version>-mingw`
and `SDL3-devel-<version>-mingw` from the libsdl-org releases) and run with the
official `SDL2.dll`/`SDL3.dll` from `SDL2-<version>-win32-x64.zip` and
`SDL3-<version>-win32-x64.zip`. SDL 2.32.10 and 3.4.16 have been tested.

```sh
zig build sdl-dynapi sdl-probes -Dsdl2-prefix=<SDL2-devel>/x86_64-w64-mingw32 -Dsdl3-prefix=<SDL3-devel>/x86_64-w64-mingw32
cp SDL2.dll SDL3.dll zig-out/bin/
zig-out/bin/katzensteg probe.embed.basic_sdl --frames 0
```

`sdl-probes` builds the input, audio, OpenGL and Vulkan probes and the Vulkan capture
layer, so every scenario in [probe-parity.md](probe-parity.md) runs from its
launcher profile (`probe.input`, `probe.gl.sdl3`, `probe.vulkan`, ...). Windows
has no system Vulkan headers or loader import library without the Vulkan SDK:
the build fetches the pinned Khronos `Vulkan-Headers` package and makes an
import library for `vulkan-1.dll` from `examples/probes/windows/vulkan-1.def`.
Running the Vulkan probes needs only the Vulkan runtime a GPU driver installs.
The `capture.vulkan` profile fragment points `VK_LAYER_PATH` at
`profiles/vulkan/windows`, whose manifest loads
`zig-out/bin/katzensteg-vulkan-layer.dll`. The layer finds the runtime in the
SDL adapter library already loaded in the process.

`zig-out/bin` then holds `katzensteg.exe`, `katzensteg-sdl2.dll`,
`katzensteg-sdl3.dll`, `basic-sdl-demo.exe` and `basic-sdl3-demo.exe`. SDL loads
the Katzensteg library through its dynamic API; nothing is injected into the
process (see [Injection](launcher.md#injection)). The runtime draws on the
console the application is attached to (`CONIN$` and `CONOUT$`). Consoles report
no pixel size, so it asks the terminal with `CSI 14 t` and `CSI 16 t`. The SDL
adapter profiles hide the application's own window on Windows, so it cannot
take keyboard focus from the terminal. `basic-sdl-demo` draws a square for each
key it receives and quits on Escape or `q`; `--frames 0` keeps it running.

Katzensteg runs on the application's threads, and applications built with
MSVC reserve 1 MiB for their main thread. Katzensteg's initialization,
teardown and log file opening can need more than that in Debug builds (the
standard library's Windows path conversion alone takes about 1 MiB of frame
there), so on Windows they run on a helper thread with a 16 MiB stack
(`platform.runOnLargeStack`) that the calling thread waits for. The Windows
builds of `basic-sdl-demo` and `basic-sdl3-demo` reserve 1 MiB like an MSVC
application, so probe runs catch work that needs more. Launcher profiles use
`queued_replay`, which composes frames on Katzensteg's worker thread; a direct
run without the launcher composes on the application thread (`sync_compose`)
and still overflows a 1 MiB stack in Debug builds.

Real applications are listed with their Windows builds in
[external-projects.md](external-projects.md#windows).

Kitty graphics need a terminal behind a ConPTY that passes APC sequences
through, such as a Wheelhouse Cleat pane with Cleat's bundled ConPTY; the inbox
ConPTY drops them. In a Cleat pane the probe finds ghostty and uses whole-file
(`t=f`) uploads. `t=s` reports unsupported on Windows, because a named file
mapping gives no consumption signal.

The termscene programs need no SDL:

```sh
zig build termscene-examples
```

This installs `ttytris`, `termscene-demo`, `kitty-placement-repro` and
`kitty-show-ppm`. `platform.terminal` puts the console into virtual-terminal
input and output mode, and raw console reads return what is available, like
termios `VMIN=0`/`VTIME=0`.

Not yet on Windows: resizing the terminal while an application runs (there is
no `SIGWINCH`), the launcher's quit supervision after Ctrl-] `q` (the SDL quit
event is still sent), not waiting for orphaned descendants that hold the
application's output pipe, and Whiskers.

`zig build test` still fails overall on Windows. Pass the same `-Dsdl2-prefix`
and `-Dsdl3-prefix` to build and run the runtime, preload and SDL adapter
suites. The desktop WM suites do not build; the launcher destination test and
two gamescope profile tests fail as before. Hosted-presentation and other
POSIX-only cases are skipped.

## Logs

Runtime diagnostics go to `/tmp/katzensteg-*` (`%TEMP%\katzensteg-*` on Windows).
Set `KATZENSTEG_LOG_DIR` to put them, and the launcher's default profile
output, in another directory; the audio probe tests use a directory per run.

```sh
ls /tmp/katzensteg-*.log
ls /tmp/katzensteg-*.out
```

Do not write diagnostics from captured runtime paths to stdout or stderr. The terminal may be using those streams for graphics output.

## Profiles Over Scripts

Prefer adding or fixing a launcher profile over adding a one-off shell script. Profiles make app launch behavior inspectable through `--dry-run` and keep repeated setup in one place.

## Useful First Checks

On a new machine:

```sh
zig build
./zig-out/bin/katzensteg --dry-run probe.input
./zig-out/bin/katzensteg probe.input
```

If that works, move on to real app profiles only after checking `docs/external-projects.md`.

## Probe Dry-Run Checks

Use dry-runs to confirm probe wiring and adapter selection before interactive runs.

```sh
./zig-out/bin/katzensteg --dry-run probe.embed.basic_sdl
./zig-out/bin/katzensteg --dry-run probe.embed.basic_sdl3
./zig-out/bin/katzensteg --dry-run probe.input
./zig-out/bin/katzensteg --dry-run probe.input.sdl3
./zig-out/bin/katzensteg --dry-run probe.gl
./zig-out/bin/katzensteg --dry-run probe.gl.sdl3
./zig-out/bin/katzensteg --dry-run probe.metal       # macOS
./zig-out/bin/katzensteg --dry-run probe.metal.sdl3  # macOS
./zig-out/bin/katzensteg --dry-run probe.vulkan
./zig-out/bin/katzensteg --dry-run probe.vulkan.sdl3
```

## Git Hooks

Enable the repo hooks to catch local workflow mistakes such as agent-prefixed
commit messages and branch names:

```sh
git config core.hooksPath .githooks
```

## Optional cleat provider

Cleat is off by default. The default build and tests need neither Rust nor
cleat. To build the daemon provider and run its byte/state integration tests:

```bash
python3 scripts/katzensteg/prepare_cleat.py --prefix /tmp/ks-cleat
zig build -Dcleat=true -Dcleat-prefix=/tmp/ks-cleat
zig build test -Dcleat=true -Dcleat-prefix=/tmp/ks-cleat
```

`--in-tree` uses the clean sibling `cleat/` in the same Git work tree.
In the monorepo tree, where `katzensteg/` sits beside `cleat/` and `jackstay/`,
CI passes `--in-tree` to both helpers, so a pull request builds against the
tree's own sources; the provider still checks the ABI and protocol in
`profiles/cleat-dependency.json`, so a Cleat ABI change in the tree updates that
file in the same change.

Preparation builds the pinned Ghostty VT engine, cleat library, and cleat binary
from `profiles/cleat-dependency.json`. It requires Git, Cargo/rustup (the pinned
cleat toolchain), Bash, curl, and tar; the upstream preparation tool downloads
its pinned Zig toolchain if needed. `--source <checkout>` uses a clean checkout
at the exact pinned revision. The prepared prefix contains `include/`, `lib/`,
and `bin/cleat`. The library must come from the same cleat revision as the
installed binary. Provider open checks the library's reported ABI and the
selected binary's `cleat --version` protocol against the pin, returning a
mismatch with both expected and actual pairs before connecting.

`zig build test-cleat` with the same options runs the provider and desktop session tests.
`zig build test-session` with those options runs the session content and navigation unit
tests without the desktop event loop (useful where `io_uring` is unavailable).
The integration harness starts its own daemon in a temporary runtime root, passes
that root explicitly to the provider, and stops only that daemon. Session
handles and render borrows belong to one caller thread; release each update
before another pull or session destruction, and destroy sessions before closing
the provider. No window-manager integration is enabled by this dependency.

### Desktop session windows

With cleat enabled, `--term [command]` starts a session and `--attach <id>`
attaches an existing one. The [launch prompt](launcher.md) offers the same forms.
`KATZENSTEG_CLEAT_BINARY` selects the binary for the version check (default
`cleat`); `CLEAT_RUNTIME_DIR` selects the provider's runtime root. Close detaches,
and quitting the WM detaches every session. New sessions receive the outer
terminal's queried default colours; attached sessions keep their existing ones.

`zig build wm` builds just the desktop, and `zig build test-wm` runs its
standalone unit tests. With `-Dcleat=true -Dcleat-prefix=<prepared-prefix>`,
`zig build test-cleat` also runs the desktop PTY scenarios against a private
daemon. These check terminal bytes and daemon state without a graphical terminal.

The default `zig build test` gate with cleat enabled additionally installs the
SDL probe and its runtime, then runs the real-producer overlap scenario. It
requires the usual full-build development dependencies.
