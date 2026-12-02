# rn-worktree-run

An agent skill for [Claude Code](https://claude.com/claude-code) and [Codex](https://github.com/openai/codex) that makes React Native dev builds fast inside **git worktrees** on macOS.

A fresh worktree usually means a fresh `yarn install`, a fresh `pod install`, and a full native compile in a new DerivedData / `.cxx` directory. That makes every new worktree take many minutes before the app shows up. This skill removes most of that work:

| Step | Without | With rn-worktree-run |
| --- | --- | --- |
| `node_modules`, `.yarn/cache`, `ios/Pods` | download + link again | APFS copy-on-write clone from the main worktree (no extra disk space), then a near no-op install |
| Native build when only JS/TS changed | full Xcode / Gradle build | **skipped**: the cached `.app` / `.apk` with the same native fingerprint is installed and launched |
| Native build when native code changed | compile everything from scratch | `ccache` shared across worktrees (`CCACHE_BASEDIR`), plus Gradle's build cache |

Debug builds load JavaScript from Metro, so one native binary serves every worktree whose native inputs are identical.

### One light simulator per worktree (with simlock)

When [simlock](https://github.com/callstackincubator/simlock) is installed, each worktree leases its own simulator / emulator instead of sharing whatever is booted, so parallel agents never install over each other. Recommended simlock settings for memory:

```bash
npm i -g simlock                                    # with mise, use `mise use -g npm:simlock` so repos pinning another Node still find it
simlock config set ios.defaultMode slim            # ~170 unused iOS services off: about 0.6 GB instead of 3 GB per simulator
simlock config set drivers.ios.deviceSet default   # leased simulators show up in Simulator.app and Xcode
simlock config set ios.simulator.headless false
simlock config set warmPool.enabled false          # no spare devices booted "just in case"
simlock config set android.emulator.gpu host       # Metal instead of CPU rendering
simlock config set android.emulator.audio false
simlock config set android.emulator.bootAnimation false
simlock daemon stop && simlock daemon start
```

For Android, also install [avdslim](https://github.com/kdbhalala/avdslim) and wrap the emulator binary so every launch (simlock's and Android Studio's) gets `-memory 1536 -lowram`:

```bash
brew tap kdbhalala/avdslim https://github.com/kdbhalala/avdslim.git && brew install avdslim
avdslim install-shim        # undo with: avdslim uninstall-shim
```

The script then runs `avdslim on <serial> --skip=location` on each newly leased emulator. Measured on a Pixel 9 (API 36, google_apis): about 6.2 GB stock, about 4.0 GB with the shim and guest slimming.

The lease lasts 4 hours and is renewed on every `run`. When it ends, simlock shuts the device down after 10 idle minutes and deletes it after an hour; `release` gives it back at once. Without simlock (or with `RNWT_DEVICES=local`) the script uses the booted simulator / first AVD as before; when it has to boot one itself, it slims it with [simslim](https://github.com/MobAI-App/simslim) (iOS) or avdslim (Android) if they are installed.

## Install

### As a plugin

```
/plugin marketplace add nathankim0/rn-worktree-run
/plugin install rn-worktree-run@rn-worktree-run
```

### As a personal skill for Claude Code and Codex (symlink, updates with `git pull`)

```bash
git clone https://github.com/nathankim0/rn-worktree-run ~/rn-worktree-run
~/rn-worktree-run/install.sh          # or: install.sh claude | install.sh codex
brew install ccache                   # recommended
```

This links the skill into `~/.claude/skills` and `${CODEX_HOME:-~/.codex}/skills`. Restart the agent, then ask it to "run the app on iOS" (or Android) in any worktree of a React Native repo. In Codex you can also invoke it explicitly with `$rn-worktree-run`.

### Codex skill installer

Inside Codex: "install the skill from `nathankim0/rn-worktree-run` at path `skills/rn-worktree-run`" (uses the built-in `skill-installer`). This copies the skill, so it does not update with `git pull`.

### Project-specific settings

Keep per-project values (codegen commands, extra native paths) in your personal agent instructions rather than in the skill, e.g. `~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md`:

```markdown
- In ~/my-app (and its worktrees), build/run with the rn-worktree-run skill using
  RNWT_POST_SETUP="yarn codegen" and RNWT_EXTRA_PATHS="packages".
```

Codex runs commands in a sandbox; the script needs to write to Xcode DerivedData, simulators and `~/Library/Caches`, so approve the escalated commands when asked.

## Usage without an agent

```bash
S=~/.claude/skills/rn-worktree-run/scripts/rn-worktree.sh

RNWT_POST_SETUP="yarn codegen" $S setup   # clone deps from main worktree, install, run your codegen
$S metro-status                            # free | here <pid> | other <pid> <dir>
yarn start                                 # in another terminal
$S run ios                                 # cache hit: install + launch; miss: build with ccache, then cache
$S run android
$S build ios                               # force a native rebuild
$S device ios                              # this worktree's simulator UDID / emulator serial (leases one if needed)
$S release                                 # give this worktree's simlock devices back
```

## How the native fingerprint works

The fingerprint is a hash of:

- tracked files under `ios/` (except `Podfile.lock`) or `android/`
- `package.json`, lockfiles, `patches/`, `.yarn/patches/`, `app.json`, `app.config.*`, `react-native.config.js`, `Gemfile*`
- paths listed in `RNWT_EXTRA_PATHS`
- uncommitted changes and untracked files in those paths
- `.env` (often baked into native builds by `react-native-config`)

Artifacts are cached only when they are newer than every native input of the worktree that built them. The cache keeps the 6 most recent builds per platform in `~/Library/Caches/rn-worktree-run/<repo>`.

## Configuration

| Variable | Default |
| --- | --- |
| `RNWT_POST_SETUP` | none, a command run after install (codegen, compile steps) |
| `RNWT_COPY_FILES` | `.env ios/.xcode.env.local android/local.properties` |
| `RNWT_EXTRA_PATHS` | none, e.g. `packages` for local native modules |
| `RNWT_IOS_CMD` | `<pm> run ios --no-packager` |
| `RNWT_ANDROID_CMD` | `<pm> run android --no-packager` |
| `RNWT_METRO_PORT` | `8081` |
| `RNWT_CACHE_DIR` | `~/Library/Caches/rn-worktree-run/<repo>` |
| `RNWT_DEVICES` | `auto` (simlock when installed), `simlock`, or `local` |
| `RNWT_IOS_MODEL` / `RNWT_ANDROID_MODEL` | simlock's default iPhone / phone |
| `RNWT_LEASE_TTL` | `4h` |
| `RNWT_SLIM` | `1`, set `0` to skip simslim / avdslim |
| `RNWT_AVDSLIM_ARGS` | `--skip=location` |
| `RNWT_LEASE_ARGS` | none, extra `simlock lease` arguments, e.g. `--mode full` or `--except photos,web` when slim turns off a service the app needs |

## Requirements and limits

- macOS with an APFS volume (for `cp -c`), Xcode and/or the Android SDK.
- The `ios` / `android` npm scripts must build a debug variant (the defaults of the React Native CLI do).
- Changes outside the fingerprint (ignored files, Xcode/NDK upgrades) need `build` to force a rebuild.
- Cached iOS apps are simulator builds; physical devices are not handled.
- With simlock, leased Android emulators sit on simlock's own adb server (`ANDROID_ADB_SERVER_PORT`, exported by the script). A custom `RNWT_IOS_CMD` / `RNWT_ANDROID_CMD` gets the device in `$RNWT_DEVICE`.

## License

MIT
