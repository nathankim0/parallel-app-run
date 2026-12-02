<p align="center">
  <img src="assets/banner.jpg" alt="parallel-app-run banner" width="100%">
</p>

<p align="center">
  <b>English</b> · <a href="README.ko.md">한국어</a>
</p>

# parallel-app-run

**Run your mobile app from many git worktrees at once, each on its own simulator, in seconds instead of minutes.**

## What it is

An agent skill for [Claude Code](https://claude.com/claude-code) and [Codex](https://github.com/openai/codex), backed by one Bash script. It builds and runs React Native (and Expo), Flutter, native Android and native iOS apps on macOS. It is made for parallel work: several agents, or you and an agent, each in a separate worktree.

## Why it exists

A fresh worktree means a fresh `yarn install`, a fresh `pod install`, a full native compile in a new build folder, and a fight over the one booted simulator. With several agents working in parallel, that is minutes per worktree and apps installing over each other. Most of that work repeats what another worktree already did. This skill does each piece once and reuses it.

## What it does

| Step | Without | With parallel-app-run |
| --- | --- | --- |
| Dependencies (`node_modules`, `.yarn/cache`, `ios/Pods`) | download and link again | APFS copy-on-write clone from the main worktree, then a near no-op install |
| Native build when the binary's inputs did not change | full Xcode / Gradle build | **skipped**: the cached `.app` / `.apk` with the same fingerprint is installed and launched |
| Native build when they did | compile everything | ccache shared across worktrees, Gradle build cache, only the device's ABI |
| Devices | every worktree drives the booted simulator | with [simlock](https://github.com/callstackincubator/simlock), one slim simulator / emulator per worktree |
| "Why is it slow?" | guesswork | `doctor` checks the setup, `stats` shows hit rate and times |

What the fingerprint covers depends on the project:

| Project | Detected by | A cached build is reused when |
| --- | --- | --- |
| React Native, Expo | `react-native` or `expo` in `package.json` | native inputs match (`ios/` or `android/`, package files, lockfiles, patches, app config, `.env`). JS comes from Metro, so JS-only changes always hit. |
| Flutter | `sdk: flutter` in `pubspec.yaml` | all app code matches (tests and docs excluded) |
| Native Android / iOS | anything else with a Gradle or Xcode project | all code for that platform matches (docs excluded) |

For Flutter and native apps the hit comes from worktrees on the same code: several agents starting from one commit, review and QA worktrees, switching back to a branch you already built.

## Example

A React Native app (about 1,200 Gradle tasks), run twice in the same worktree on a leased emulator. Real output, trimmed:

```text
$ $S run android
[parallel-app-run] leased Pixel 9 (full) emulator-5586
[parallel-app-run] cache miss: building android for arm64-v8a
[parallel-app-run] build: yarn run android --no-packager --deviceId emulator-5586
BUILD SUCCESSFUL in 36s
1219 actionable tasks: 128 executed, 3 from cache, 1088 up-to-date
[parallel-app-run] cached: ~/Library/Caches/parallel-app-run/my-app/android-602347b4ed4374ac-arm64-v8a
[parallel-app-run] miss android in 41s (exit 0)

$ $S run android
[parallel-app-run] cache hit: ~/Library/Caches/parallel-app-run/my-app/android-602347b4ed4374ac-arm64-v8a/app-dev-debug.apk (skipping native build)
[parallel-app-run] hit android in 0s (exit 0)
```

The 41 s miss already had a warm Gradle cache; a cold build of the same app takes minutes. Every other worktree with the same native inputs gets the hit path, whatever its JS changes.

## Requirements

- macOS on an APFS volume (for `cp -c`)
- Xcode for iOS, the Android SDK for Android
- Node for React Native, Flutter on `PATH` for Flutter
- Recommended: `brew install ccache`, [simlock](https://github.com/callstackincubator/simlock) for one device per worktree, [simslim](https://github.com/MobAI-App/simslim) and [avdslim](https://github.com/kdbhalala/avdslim) for lighter devices

## Install

### As a Claude Code plugin

```
/plugin marketplace add nathankim0/parallel-app-run
/plugin install parallel-app-run@parallel-app-run
```

### As a personal skill for Claude Code and Codex (symlink, updates with `git pull`)

```bash
git clone https://github.com/nathankim0/parallel-app-run ~/parallel-app-run
~/parallel-app-run/install.sh          # or: install.sh claude | install.sh codex
brew install ccache                    # recommended
```

This links the skill into `~/.claude/skills` and `${CODEX_HOME:-~/.codex}/skills`, and removes a link left by the old name `rn-worktree-run`. Restart the agent, then ask it to "run the app on iOS" (or Android) in any worktree. In Codex you can also call it with `$parallel-app-run`.

### Codex skill installer

Inside Codex: "install the skill from `nathankim0/parallel-app-run` at path `skills/parallel-app-run`". This copies the skill, so it does not update with `git pull`.

### Upgrading from rn-worktree-run

Run `install.sh` again from the new clone. `RNWT_*` variables keep working, the cache folder moves to the new name on first use, and simlock leases carry over. The first run after the upgrade builds once, because fingerprints now include the project type.

## Usage

Ask the agent to run the app. To use the script yourself:

```bash
S=~/.claude/skills/parallel-app-run/scripts/parallel-app-run.sh

$S setup                  # clone deps from the main worktree and install (PAR_POST_SETUP runs codegen)
$S plan ios               # project type, fingerprint, cache hit or miss, build command; changes nothing
$S run ios                # cache hit: install and launch; miss: build, launch, cache
$S run android
$S build android          # ignore the cache and rebuild
$S warm ios               # Flutter / native: build and cache without a device
$S stats                  # hit rate, median times, ccache hits during builds, cache size
$S doctor                 # check APFS, ccache, simlock, Gradle caches, Xcode
$S metro-status           # React Native: free | here <pid> | other <pid> <dir>
$S device ios             # this worktree's simulator UDID / emulator serial
$S release                # give this worktree's simlock devices back
```

Keep per-project values in your own agent instructions, not in the skill:

```markdown
- In ~/my-app (and its worktrees), run the app with the parallel-app-run skill using
  PAR_POST_SETUP="yarn codegen" and PAR_EXTRA_PATHS="packages".
```

### Settings

| Variable | Default |
| --- | --- |
| `PAR_PROJECT` | detected: `react-native`, `flutter` or `native` |
| `PAR_ANDROID_DIR` / `PAR_IOS_DIR` | `android/` and `ios/` when present, else the repo root |
| `PAR_ANDROID_MODULE` | `app` (native Android) |
| `PAR_IOS_SCHEME` | first scheme from `xcodebuild -list` (native iOS) |
| `PAR_ANDROID_ABI` | `auto` builds only the device's ABI; `all` builds every ABI |
| `PAR_IOS_CMD` / `PAR_ANDROID_CMD` | per project type; a custom command becomes part of the fingerprint |
| `PAR_POST_SETUP` | none, a command run after install (codegen, compile steps) |
| `PAR_COPY_FILES` | `.env .env.local local.properties ios/.xcode.env.local android/local.properties` |
| `PAR_EXTRA_PATHS` | none, React Native paths that affect the native build, e.g. `packages` |
| `PAR_METRO_PORT` | `8081` |
| `PAR_CACHE_DIR` / `PAR_CACHE_KEEP` | `~/Library/Caches/parallel-app-run/<repo>` / `6` builds per platform |
| `PAR_DEVICES` | `auto` (simlock when installed), `simlock`, or `local` |
| `PAR_IOS_MODEL` / `PAR_ANDROID_MODEL` | simlock's default iPhone / phone |
| `PAR_LEASE_TTL` | `4h`, renewed on every run |
| `PAR_SLIM` | `1`, set `0` to skip simslim / avdslim |
| `PAR_AVDSLIM_ARGS` | `--skip=location` |
| `PAR_LEASE_ARGS` | none, extra `simlock lease` arguments such as `--mode full` |

### Light devices with simlock

Recommended simlock settings for memory:

```bash
npm i -g simlock                                    # with mise: mise use -g npm:simlock
simlock config set ios.defaultMode slim            # about 0.6 GB instead of 3 GB per simulator
simlock config set drivers.ios.deviceSet default   # leased simulators show up in Simulator.app and Xcode
simlock config set warmPool.enabled false
simlock config set android.emulator.gpu host
simlock config set android.emulator.audio false
simlock config set android.emulator.bootAnimation false
simlock daemon stop && simlock daemon start
brew tap kdbhalala/avdslim https://github.com/kdbhalala/avdslim.git && brew install avdslim
avdslim install-shim                               # every emulator launch gets -memory 1536 -lowram
```

The lease lasts 4 hours and renews on every `run`. Without simlock (or with `PAR_DEVICES=local`) the script uses the booted simulator or the first AVD, and slims devices it boots itself.

## Limits

- Debug builds on simulators and emulators only. No release builds, no physical devices.
- Inputs outside the fingerprint (ignored files, Xcode / NDK / Flutter upgrades) need `build` to force a rebuild.
- React Native's `ios` / `android` scripts must build a debug variant (the CLI default).
- `warm` does not support React Native, whose CLI installs while it builds.
- Verified end to end on a real React Native app (Android and iOS: miss, then a hit in 0 to 1 s). Flutter and native project support is covered by the device-free tests in `tests/smoke.sh`; reports from real projects are welcome.

## Repository layout

```text
skills/parallel-app-run/SKILL.md                    # instructions the agent follows
skills/parallel-app-run/scripts/parallel-app-run.sh # the script
skills/parallel-app-run/agents/openai.yaml          # Codex metadata
tests/smoke.sh                                       # device-free tests
install.sh                                           # symlink installer
.claude-plugin/                                      # plugin and marketplace metadata
```

## Credits

Device sharing by [simlock](https://github.com/callstackincubator/simlock). Lighter devices by [simslim](https://github.com/MobAI-App/simslim) and [avdslim](https://github.com/kdbhalala/avdslim). Compile sharing by [ccache](https://ccache.dev).

## License

MIT
