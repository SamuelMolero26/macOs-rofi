# ADR 0003: Keep rofi resident for hotkey launches

## Status

Accepted — 2026-12-09: the hybrid (option 2). Proposed 2026-11-17.

## Context

rofi runs as one process per invocation, like upstream: a hotkey (skhd) spawns
`rofi -show drun`, which loads config, discovers modes, starts AppKit, builds
the panel and shows it. Spotlight is resident and only reveals an existing
window, so it appears in roughly 30–50ms.

Measured on 2026-11-17 for `-show drun -show-icons` (release build, external
watcher polling `CGWindowListCopyWindowInfo` for the panel being on screen):

| Stage                                   | Cost       |
|-----------------------------------------|------------|
| spawn and dyld to `main`                | ~18ms      |
| config and options                      | ~19ms      |
| discovery: apps, `$PATH`, ssh           | ~50–70ms   |
| `NSApplication.shared`                  | ~35ms      |
| panel window and layout                 | ~50ms      |
| `run` to `applicationDidFinishLaunching` | ~30ms      |
| present                                 | ~8ms       |

Discovery fixes (`readdir` scans, parallel bundle reads) and overlapping
discovery with the window server connection bring the panel on screen in about
180ms, down from ~430ms. About 120ms of what remains is AppKit start-up, which
a new process pays every time. Tried and rejected: presenting before
`application.run()` (no gain) and starting with the `.accessory` policy (~15ms,
within noise, and `.regular` exists for activation reliability).

## Options

1. **Per-process (current).** Upstream's model; ~180ms floor.
2. **Hybrid.** A resident process (LaunchAgent) serves the hotkey `-show`
   launcher only. `rofi -dmenu` from scripts stays per-process, exactly as
   upstream. Expected ~30–60ms where latency is felt.
3. **Full daemon.** Every invocation is a thin client forwarding to a resident
   process.

Containers were considered and rejected: containers on macOS run Linux in a
VM, which has no AppKit, window server, NSWorkspace or Accessibility API, and
container start-up adds latency instead of removing it.

## Consequences of a resident process

- **Activation (highest risk).** A freshly spawned app may activate itself; a
  resident app asked to activate over IPC did not receive the input event, and
  macOS 14 made activation cooperative (`activate(ignoringOtherApps:)` is
  deprecated). The panel could show while keystrokes go to the previous app.
  Launchers that work register the global hotkey themselves and/or use a
  `.nonactivatingPanel` that becomes key without activating the app.
- **CLI contract (full daemon only).** Raw argv bytes, streamed stdin (async
  dmenu reader, FIFOs, `-input`), stdout, exit codes (`kb-custom-N` returns
  10–28), cwd, environment and Ctrl-C must cross a socket.
- **Freshness.** Config, theme, apps, `$PATH`, `known_hosts` and history are
  read fresh by every process today. A resident process must watch them
  (FSEvents) or re-read per show. A LaunchAgent's `$PATH` is launchd's, not the
  user's shell's, so `run` would list the wrong commands unless the client
  sends its environment.
- **Children.** Apps and commands launched from `drun`/`run` inherit the
  resident process's environment and working directory.
- **Lifecycle.** LaunchAgent plist, start at login, `KeepAlive` restarts,
  client/daemon version skew after `make build`, stale sockets, and a fallback
  to the in-process path, which means two launch paths to maintain.
- **Permissions.** The Accessibility grant (`window` mode) moves to the
  resident binary; an unsigned rebuild changes its code hash and can drop the
  grant. A signed `.app` bundle gives a stable identity.
- **Resources.** ~30–60MB resident, idle CPU ~0. Not a concern.

## Spike results (2026-12-09, macOS 27.2.1)

A throwaway resident server ran as a LaunchAgent (`KeepAlive`), with a
pre-built `.borderless` + `.nonactivatingPanel` and an `.accessory` policy. An
skhd hotkey ran a client that sent `PATH`, cwd, a build id and a timestamp over
a Unix socket.

- **Activation: passes.** Over 4 hotkey shows the panel became key without
  taking frontmost from the previous app, received every keystroke (`a`, `b`,
  `c`, Return), and never lost key while open. Every show started from the
  same terminal (Rex). Browsers and fullscreen apps were not tried.
- **Latency.** The panel is on screen ~10ms after the client sends. The rest
  of the 58–68ms per show was re-reading `$PATH` and the app roots. The client
  round trip is 0.6ms, and client start-up is under 10ms.
- **Freshness.** launchd's `PATH` is `/usr/bin:/bin:/usr/sbin:/sbin`, so the
  client must send its environment. Re-reading on every show costs 49–128ms
  (~5,900 commands in 33 directories), which loses most of the gain. FSEvents
  on the app roots, config, `~/.ssh` and the `PATH` directories reported a
  change ~51ms after it happened. Watch, and rebuild a list only when its
  source changes.
- **Launch paths.** The client falls back to the in-process path, at 160–415ms,
  when no server is listening. A crashed server's stale socket is removed when
  the next server starts. On a build-id mismatch the server exits for launchd
  to restart the new binary, and the client falls back for that one show.
- **Permissions.** Not spiked. After an unsigned rebuild, rofi asks the user to
  grant Accessibility again, and the user approves the prompt.

## Decision

The hybrid (option 2). The full daemon is rejected: it would carry the whole
`-dmenu` contract (streamed stdin, raw bytes, exit codes 10–28) across a
socket to speed up scripts, where nobody waits on start-up.

1. **Server.** `rofi -resident` listens on `rofi.sock` in the per-user
   temporary directory (`ROFI_RESIDENT_SOCKET` overrides it) and serves one
   `-show` at a time. It refuses peers of another uid. A `-show` while a panel
   is open cancels that panel, as Esc does, and exits 1, so the same hotkey
   toggles rofi. Its panels are `.nonactivatingPanel`, so the launching
   app stays frontmost. Homebrew runs it as a service (`brew services start
   rofi`).
2. **Client.** Every `-show` that is not `-dmenu` or `-dump-config` connects
   first. It sends its stdin, stdout and stderr as file descriptors, and its
   raw argv, cwd, environment and identity (resolved executable path and
   mtime) as one length-prefixed message. It exits with the one-byte status
   the server replies. With no server, or no reply, it runs in-process.
3. **The server runs a request as its client.** It moves the client's
   descriptors onto its own stdio, changes to the client's directory and
   replaces its environment before running the same `-show` code. Modes,
   configuration lookup and launched children therefore see the client's
   `PATH`, `HOME` and cwd with no change of their own.
4. **Builds.** A request from another build gets no reply. If the server's
   own binary changed on disk, it exits for launchd to restart the new one.
5. **Ctrl-C.** The client keeps the default SIGINT action, so it dies the way
   rofi does, and shells see the signal. While a panel is open, the server
   watches the client's socket; a hang-up ends the server and its panel, and
   launchd starts a fresh one.
6. **Permissions.** Window mode asks for Accessibility from the server
   binary. After an unsigned rebuild the user approves the prompt again.
7. **Freshness.** The server keeps drun's application list and run's `$PATH`
   names between shows (`DiscoveryCache`). Each entry watches the directories
   it was read from (the application roots, the `$PATH` directories) with
   FSEvents, recursively, and is dropped on any change below them; the next
   show reads again. The watch starts before the read, so a change during
   the read is not kept. Measured on 2026-12-09 with a debug build, a warm
   `-show drun` built its modes in ~19ms instead of ~85ms, and put the panel up
   ~55ms after the client started instead of ~120ms. The first show after a
   start still pays ~95ms for the cold panel.
