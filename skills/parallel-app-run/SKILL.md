---
name: parallel-app-run
description: Build and run a mobile app on the iOS simulator or Android emulator from many git worktrees at once on macOS, fast. Works with React Native (and Expo), Flutter, native Android (Gradle) and native iOS (Xcode) projects. Use when the user asks to build, run or launch the app ("앱 실행", "빌드해서 띄워", "run on iOS/Android"), especially in a worktree or with several agents in parallel. Gives each worktree its own simulator through simlock, reuses a cached debug build when the native fingerprint matches, clones dependencies with APFS copy-on-write, and shares ccache. Also answers "why is the build slow" with doctor and stats. Not for release builds, store uploads or physical devices.
---

# parallel-app-run

Use when the user asks to build or run the app. Run every command from the root of the worktree you are working in.

Set `S` to `scripts/parallel-app-run.sh` in this skill's directory (the directory containing this `SKILL.md`):

```bash
S=~/.claude/skills/parallel-app-run/scripts/parallel-app-run.sh   # Claude Code
S=~/.codex/skills/parallel-app-run/scripts/parallel-app-run.sh    # Codex
```

The script writes outside the workspace (main worktree, Xcode DerivedData, simulators, `~/Library/Caches`) and talks to `xcrun`, `adb`, simlock and Metro. In sandboxed agents such as Codex, run it with escalated permissions instead of retrying inside the sandbox.

## How it is fast

| Work | What the script does |
| --- | --- |
| Dependencies | `setup` clones `node_modules`, `.yarn/cache` and `ios/Pods` from the main worktree (first entry of `git worktree list`) with `cp -c` (APFS copy-on-write), copies untracked config (`.env`, `local.properties`, ...), then runs the install, which is near-instant when the lockfile matches. |
| Native build | `run` hashes the files that end up in the binary. A cached `.app` / `.apk` with the same fingerprint is installed and launched without compiling. React Native debug builds load JS from Metro, so only native inputs count and JS-only branches start in seconds. Flutter and native apps compile all their code in, so they hit when the code matches (parallel agents on the same commit, review and QA worktrees). A fresh build in the main worktree seeds the cache. |
| Compile on a miss | ccache shared across worktrees (`CCACHE_BASEDIR`, `CCACHE_NOHASHDIR`, `CCACHE_SLOPPINESS`), Gradle's build cache, and only the device's ABI (React Native `--active-arch-only`, Flutter `--target-platform`). Cached APKs are keyed by the ABIs they contain, so an arm64 build is never installed on an x86_64 emulator. |
| Devices | With simlock installed, each worktree leases its own slim simulator / emulator, so parallel agents never install over each other. |

## Steps

1. Read the project's agent instructions (`CLAUDE.md`, `AGENTS.md`) and build files for required codegen/compile steps after install, and pass them in order:
   ```bash
   PAR_POST_SETUP="yarn codegen && yarn build:js" $S setup
   ```
   Skip `setup` when the worktree is already installed and the lockfile has not changed; just run the compile steps.
2. Optional, no side effects: `$S plan ios` (or `android`) prints the detected project type, the fingerprint, whether the cache will hit, and the build command. Use it to tell the user what will happen, or when a result looks wrong.
3. React Native only, Metro: `$S metro-status`
   - `here <pid>`: reuse it.
   - `other <pid> <dir>`: Metro from another worktree. Cached apps use the default port, so stop it with `kill <pid>` and tell the user which directory's Metro was stopped.
   - `free`: start Metro in a new Terminal window so it keeps running:
     ```bash
     osascript -e "tell application \"Terminal\" to do script \"cd '$(git rev-parse --show-toplevel)' && yarn start\""
     ```
     Use the project's own start script.
4. App: `$S run ios` and/or `$S run android`. Native builds can take minutes: run them in the background if your agent supports it, otherwise use a long timeout (10+ minutes), and wait for completion.
   - Report whether the log said `cache hit` or `cache miss`, and the time from the final `hit|miss ... in Ns` line.
   - After changing native code in a way the fingerprint cannot see, or if a cached build looks wrong, force a rebuild with `$S build <ios|android>`.
   - Flutter: the app runs standalone; for hot reload, run the `flutter attach -d <device>` line the script prints.
   - `$S device <ios|android>` prints this worktree's device (UDID / serial) for screenshots or tests. With simlock, reach it only through simlock: `simlock adb -s <serial>` / `simlock simctl`. Never drive devices other worktrees hold.
5. When the user is done with the worktree (or asks to free memory), run `$S release`.

## When the user asks why builds are slow

- `$S doctor`: APFS, ccache hit rate, simlock / simslim / avdslim, Gradle build and configuration cache, ABI setting, Xcode and CocoaPods. Pass its `warn` lines to the user with the fix it names.
- `$S stats`: runs, hit rate, median time for hits and for builds, ccache hits during builds, cache size. Quote these numbers instead of estimating.
- Flutter and native projects: `$S warm <ios|android>` builds and caches without a device, e.g. on the main worktree before starting several agents on the same commit.

## Configuration

Settings are environment variables. The old `RNWT_*` names from rn-worktree-run still work.

| Variable | Default |
| --- | --- |
| `PAR_PROJECT` | detected: `react-native` (package.json with react-native or expo), `flutter` (pubspec.yaml with the Flutter SDK), otherwise `native` |
| `PAR_ANDROID_DIR` / `PAR_IOS_DIR` | `android/` and `ios/` when present, else the repo root |
| `PAR_ANDROID_MODULE` | `app` (native Android) |
| `PAR_IOS_SCHEME` | first scheme from `xcodebuild -list` (native iOS) |
| `PAR_ANDROID_ABI` | `auto` (device ABI only); `all` builds every ABI |
| `PAR_IOS_CMD` / `PAR_ANDROID_CMD` | React Native: `<pm> run ios|android` with `--no-packager` (Expo: `--no-bundler`) and the device; Flutter: `flutter build ...`; native: `xcodebuild ...` / `./gradlew :app:assembleDebug` |
| `PAR_POST_SETUP` | none |
| `PAR_COPY_FILES` | `.env .env.local local.properties ios/.xcode.env.local android/local.properties` |
| `PAR_EXTRA_PATHS` | none (React Native: local native packages, e.g. `packages`) |
| `PAR_METRO_PORT` | `8081` |
| `PAR_CACHE_DIR` / `PAR_CACHE_KEEP` | `~/Library/Caches/parallel-app-run/<repo>` / `6` builds per platform |
| `PAR_DEVICES` | `auto` (simlock when installed) / `simlock` / `local` |
| `PAR_IOS_MODEL`, `PAR_ANDROID_MODEL` | simlock defaults |
| `PAR_LEASE_TTL` | `4h` |
| `PAR_SLIM` | `1` (slim devices the script starts with simslim / avdslim when installed) |
| `PAR_AVDSLIM_ARGS` | `--skip=location` |
| `PAR_LEASE_ARGS` | none (e.g. `--mode full`, `--except photos,web` if slim breaks a feature) |

A custom `PAR_*_CMD` is part of the fingerprint, so builds of different variants never share a cache entry. For Flutter and native projects the command only builds; the script installs and launches the result.

## Notes

- If simlock is on PATH but fails to run (e.g. a mise/asdf shim in a repo that pins a Node version without simlock), the script stops instead of falling back to local devices. Install simlock independent of project Node versions (`mise use -g npm:simlock`).
- Without simlock (`PAR_DEVICES=local`), iOS boots the first available iPhone simulator if none is booted and Android starts the first AVD if no device is connected.
- simlock slim mode turns off iOS services such as Siri, Spotlight, iCloud, Photos and web. If a feature under test needs one, pass `PAR_LEASE_ARGS="--except <name>"` (or `--mode full`) and `$S release` first so the next run leases a fresh device.
- Native inputs outside the fingerprint (ignored files, Xcode/NDK/Flutter upgrades) require `build`.
- Untracked files Xcode creates (`xcshareddata/swiftpm/Package.resolved`, `xcuserdata`, workspace settings) are left out of the fingerprint. A committed `Package.resolved` counts. If you change Swift package versions without committing them, run `build`.
- Expo: scripts that only start the dev server (`expo start --android`) are replaced with `npx expo run:<platform>`. Before `expo prebuild`, the fingerprint covers package files and app config, so JS-only changes still hit.
- The first build after an upgrade from rn-worktree-run is a miss: the cache folder moves to the new name, but fingerprints now include the project type.
- Report actual timings from the log and `stats`, and ccache numbers from `stats` or `ccache -s`, as facts, not assumptions.
- On failure, report the real error. If Pods fail right after cloning, `rm -rf ios/Pods` and run `$S run ios` once more.
