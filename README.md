# TuneBouncer

TuneBouncer closes Apple Music the moment it starts, so it stops opening by itself.

Music often starts on its own: when Bluetooth headphones connect or switch between Macs and send a "play", when you press a media key, or when AirPods reconnect. macOS then starts Music because no other player is open. TuneBouncer watches for that and closes Music (and old iTunes) at once.

It is a small menu-bar app that is also a command-line tool. You can click it, or control it from a terminal or an AI agent. Both use the same settings.

## Install

You need a Mac and Apple's free command line tools (`xcode-select --install` if `swiftc` is missing).

```
git clone https://github.com/CaptainCodeAU/TuneBouncer.git
cd TuneBouncer
bin/tunebouncer --install
```

This compiles TuneBouncer on your Mac, puts `TuneBouncer.app` in `~/Applications`, starts it, and starts it again at every login. If `~/.local/bin` exists, the `tunebouncer` command is linked there.

Why it compiles on your Mac: an app built on the Mac it runs on is not blocked by Gatekeeper. So there is no download to approve, and no paid Apple certificate is needed. It works on Apple Silicon and Intel Macs.

## Use it

From the menu bar (a raised-hand icon): turn it on or off, pick the log level, open the log, hide the icon.

From a terminal:

```
tunebouncer status            on or off, settings, whether it is running, recent closes
tunebouncer status --json     the same, for scripts and agents
tunebouncer off               let Music run (TuneBouncer stays installed)
tunebouncer on                close Music again (and close it now, if it is open)
tunebouncer set KEY VALUE     change a setting (below)
tunebouncer get [KEY]         show settings
tunebouncer log [N]           the last N log lines
tunebouncer sweep             close Music now if it is running
```

### Settings

| Setting | Values | Default | What it does |
|---|---|---|---|
| `enabled` | `on`, `off` | `on` | Whether Music is closed. |
| `menuBarIcon` | `on`, `off` | `on` | Show the menu-bar icon. Off suits terminal users and agents. |
| `logLevel` | `off`, `quits`, `detailed` | `quits` | `quits` logs one line per close. `detailed` adds how it was caught, the parent process and the frontmost app. |
| `replacementApp` | a bundle id or app path, or `off` | `off` | Open this app instead whenever Music is closed (for example `com.spotify.client`). |

Settings are stored in the preferences domain `com.captaincodeau.tunebouncer`.

If you hid the icon, show it again with `tunebouncer set menuBarIcon on`, or by opening `TuneBouncer.app` from Finder.

### The log

The log is at `~/Library/Logs/TuneBouncer/tunebouncer.log` (rolled over at 1 MB). Every line also goes to the macOS log:

```
log show --last 1d --predicate 'subsystem == "com.captaincodeau.tunebouncer"'
```

What the detailed log can and cannot tell you: it names how the start was caught (`willLaunch`, `didLaunch` or `sweep`), the parent process (usually `launchd`, since macOS starts apps for others) and the app in front at that moment. It cannot name the headphones or the service that asked macOS to start Music.

## How it catches Music

1. Just before an app starts (`willLaunch`): Music is closed before it can play.
2. Just after an app starts (`didLaunch`): catches a start the first check missed.
3. A sweep when TuneBouncer starts (at login) and whenever it is switched back on.

Music is closed forcibly, at once, because a polite quit gives it time to start playing.

## Uninstall

```
bin/tunebouncer --uninstall           stop it; move the app and its login job to the Trash
bin/tunebouncer --uninstall --purge   also clear its settings
```

Nothing is deleted for good: everything goes to the Trash.

## Test

```
tests/selftest.sh     builds to a temp folder and checks settings, log levels and the log file
tests/live-music.sh   with TuneBouncer installed: starts Music and checks it is closed and logged
```

## Thanks

The idea comes from [noTunes](https://github.com/tombonez/noTunes). TuneBouncer adds a login job, a command-line tool, settings shared by the menu and the terminal, and a log.

## License

MIT. See [LICENSE](LICENSE).
