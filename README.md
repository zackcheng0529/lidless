# Lidless

A macOS menu bar app that keeps a MacBook running with the lid shut, so coding agents (Claude Code, Codex,
Gemini CLI, aider, opencode…) can finish their work. Then it puts the Mac to sleep once they're done.

Inspired by [Pilot Light](https://github.com/CyrisXD/pilot-light). This is a separate implementation. Install only one
of the two helpers: each one's watchdog turns sleep back on whenever its own app isn't running, so they undo each other.

## What it does when the lid closes

- Keeps the Mac awake (`pmset disablesleep`, the one setting that survives a lid close).
- Switches to Low Power Mode and turns the display off, then restores your exact per-source setting when the lid opens.
- **While agents are working** (default): watches every agent process and all its descendants (shells, compilers,
  test runners). Once their combined CPU stays under 3% of a core for the idle limit (5 min by default), it lets the
  Mac sleep. Choose **Always** to stay awake until you open the lid.
- Sleeps anyway when the Mac gets too hot or the battery drops below your limit (15% by default).
- Leaves things alone in clamshell desk use (external display connected), on logout or user switch, and, if you
  turn off *Keep running when screen locked*, once the screen locks.

While Lidless is on, the Mac also won't idle-sleep with the lid open (the display still sleeps), because the setting
has to be in place before the lid closes.

Quitting, logging out, shutting down, `kill`, or a crash all turn lid-close sleep back on. Crashes are covered by
a watchdog launch agent that checks once a minute.

## Install

### Download

Get `Lidless-<version>.zip` from [Releases](../../releases), unzip it and move `Lidless.app` to `/Applications`.
The app is ad-hoc signed, not notarized, so macOS blocks it the first time. Allow it once in
**System Settings → Privacy & Security → Open Anyway**, or run:

```sh
xattr -dr com.apple.quarantine /Applications/Lidless.app
```

### Build from source

```sh
./build.sh                          # → build/Lidless.app (universal, macOS 13+)
cp -R build/Lidless.app /Applications/
open /Applications/Lidless.app
```

Then choose **Install helper (admin)…** from the menu. It adds `/etc/sudoers.d/lidless` (checked with `visudo`
first), which lets your user run only `pmset -a disablesleep 0|1` and the `powermode`/`lowpowermode` settings
without a password, and nothing else.

To remove it: **Remove helper…** in the menu, or `sudo rm /etc/sudoers.d/lidless`.

## Agents

Detected by process name: `claude codex gemini aider opencode cursor-agent amp goose qwen crush`. Script installs
(`node …/bin/gemini`, `python3 …/bin/aider`) are matched by the script name. To change the list or the threshold:

```sh
defaults write com.appxtream.lidless agentNames -array claude codex my-agent
defaults write com.appxtream.lidless busyLoad -float 0.05   # 5% of one core
```

`Lidless --agents 20` shows what's detected and how busy it is over 20 seconds.

Busy means CPU use. An agent that waits on a long model response without printing anything can look idle, so
if your agents pause for long stretches, raise the idle limit in the menu (up to 30 min).

## Testing

```sh
build/Lidless.app/Contents/MacOS/Lidless --selftest
# Whole lid-close flow without touching power settings: pmset calls are logged instead of run,
# and a file stands in for the lid.
echo open > /tmp/lid
LIDLESS_FAKE_LID=/tmp/lid build/Lidless.app/Contents/MacOS/Lidless --dry-run -idleMinutes 1
echo closed > /tmp/lid   # in another terminal; watch Console or stderr
```

## License

MIT, see [LICENSE](LICENSE).
