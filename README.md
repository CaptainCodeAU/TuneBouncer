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

From the menu bar (a raised-hand icon): see whether it is on, the replacement app and how many times it closed Music today; turn it on or off; open Music on purpose; pick the log level; open the log; hide the icon.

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
tunebouncer allow             let Music run on purpose (below)
tunebouncer doctor            check it is working (below)
```

### Opening Music on purpose

Sometimes you do want Music. Click **Open Music** in the menu, or run:

```
tunebouncer allow             the next Music start (within 2 minutes) may run, until Music quits
tunebouncer allow 30m         Music may run for 30 minutes (also 90s, 1h; at most 24h)
tunebouncer allow off         end it now; Music is closed again
```

When the allowance ends, TuneBouncer closes Music again from then on: when Music quits, or when the time is up (then a Music still running is closed too). If TuneBouncer is off, `allow` says so and changes nothing, since nothing is closing Music anyway. Every allowance is logged.

### Is it working?

```
tunebouncer doctor
```

It shows the macOS version, whether the login job (the LaunchAgent) is there and loaded, whether the agent is running, the icon, the settings, any allowance and the last 5 closes. It exits with 1 and says what to do when something is wrong. Switched off is a note, not a problem.

### Settings

| Setting | Values | Default | What it does |
|---|---|---|---|
| `enabled` | `on`, `off` | `on` | Whether Music is closed. |
| `menuBarIcon` | `on`, `off` | `on` | Show the menu-bar icon. Off suits terminal users and agents. |
| `logLevel` | `off`, `quits`, `detailed` | `quits` | `quits` logs one line per close. `detailed` adds how it was caught, the parent process and the frontmost app. |
| `replacementApp` | a bundle id or app path, or `off` | `off` | Open this app instead whenever Music is closed (for example `com.spotify.client`). It is opened at most once a minute, and it is never closed itself, even if it is Music or iTunes. |

Settings are stored in the preferences domain `com.captaincodeau.tunebouncer`.

If you hid the icon, open `TuneBouncer.app` again (double-click it in `~/Applications`), or run `tunebouncer set menuBarIcon on`.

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

If Music starts more than 5 times in a minute (for example headphones that keep sending "play"), TuneBouncer still closes it every time, but logs "loop" once and then one line a minute, so the log stays readable.

## Why macOS opens Music at all

When you press Play/Pause (a media key, a headphone button, AirPods put back in your ears) and no app is playing or ready to play, macOS sends the press to its default player, Apple Music, and starts it. Bluetooth headphones that connect or switch between Macs can send that press too. TuneBouncer cannot stop macOS from asking; it closes Music as soon as it starts.

To make Play/Pause go to another player instead, keep that player open, or set it as `replacementApp` so it opens whenever Music is closed.

## What to expect on each macOS version

| macOS | What you get |
|---|---|
| 26 Tahoe | Checked: catches Music on every start tried, including back-to-back starts. Built and tested on Apple Silicon. |
| 15 Sequoia | Checked: the same, on an Intel Mac. |
| 11 Big Sur to 14 Sonoma | Not checked by us. Should work the same: it uses only the app start and quit notices macOS has had for years. noTunes users on 13 Ventura and 14 Sonoma reported Music still getting through; TuneBouncer's extra checks (after start, and sweeps) are there for that. |
| 10.15 Catalina | Not checked. Music exists from here on. The menu shows the letters TB instead of the hand icon. |
| 10.14 Mojave and older | Not checked. iTunes, not Music; TuneBouncer closes iTunes too. The menu shows TB. |

Building needs Apple's command line tools, which only install on recent macOS versions; that, more than TuneBouncer, sets the oldest Mac it runs on.

## Uninstall

```
bin/tunebouncer --uninstall           stop it; move the app and its login job to the Trash
bin/tunebouncer --uninstall --purge   also clear its settings
```

Nothing is deleted for good: everything goes to the Trash.

After you uninstall, media keys work as they did before: with no other player open, Play/Pause starts Music again. Some noTunes users found Play/Pause, Next and Previous did nothing at all after removing it (noTunes #64). We have not seen this ourselves. If it happens, open the player you want (Music, Spotify) once, so macOS has a player to send them to, or restart the Mac.

## Test

```
tests/selftest.sh     builds to a temp folder and checks settings, log levels and the log file
tests/live-music.sh   with TuneBouncer installed: starts Music and checks it is closed and logged
tests/live-allow.sh   with TuneBouncer installed: checks allow, allow TIME and allow off (about a minute)
tests/live-extras.sh  with TuneBouncer installed: the replacement app is not closed, opening the app shows the icon, the loop guard
tests/upgrade.sh      installs 0.1.0, changes a setting, installs this checkout over it, checks the setting is kept
```

The live tests and the upgrade test change the installed TuneBouncer and start Music; they put back the settings they change.

## Thanks

The idea comes from [noTunes](https://github.com/tombonez/noTunes). TuneBouncer adds a login job, a command-line tool, settings shared by the menu and the terminal, and a log. Several 0.2.0 changes come from noTunes users' issues: opening Music on purpose (#62), never closing the replacement app (#67), the loop guard (#48, #23), the fuller menu (#56, #57, #71), the icon brought back by opening the app (#29), the macOS versions (#52, #65), why Music opens (#63) and media keys after uninstall (#64).

## License

MIT. See [LICENSE](LICENSE).
