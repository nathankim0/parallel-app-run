---
name: rn-worktree-run
description: Build and run a React Native app (iOS simulator / Android emulator dev build) fast, especially inside a git worktree on macOS. Use when the user asks to build, run, or launch the app ("실행/빌드") in a React Native repo. Clones node_modules and Pods from the main worktree, skips native compilation when a build with the same native fingerprint is cached, and shares ccache across worktrees. Not for JS-only compile steps or release builds.
---

# Fast React Native build & run in worktrees

Use only when the user explicitly asks to build or run the app. Run every command from the root of the worktree you are working in.

Set `S` to `scripts/rn-worktree.sh` in this skill's directory (the directory containing this `SKILL.md`), for example:

```bash
S=~/.claude/skills/rn-worktree-run/scripts/rn-worktree.sh   # Claude Code
S=~/.codex/skills/rn-worktree-run/scripts/rn-worktree.sh    # Codex
```

The script writes outside the workspace (main worktree, Xcode DerivedData, simulators, `~/Library/Caches`) and talks to `xcrun`, `adb`, and Metro. In sandboxed agents such as Codex, run these commands with escalated permissions instead of retrying inside the sandbox.

## How it is fast

- `setup` clones `node_modules`, `.yarn/cache`, and untracked config files (`.env`, `ios/.xcode.env.local`, `android/local.properties`) from the main worktree (first entry of `git worktree list`) with `cp -c` (APFS copy-on-write), then runs the package manager's install, which is near-instant when the lockfile matches.
- `run <ios|android>` fingerprints the files that affect the native binary (`ios/` or `android/`, `package.json`, lockfiles, patches, app config, `.env`; `ios/Podfile.lock` excluded because its checksums differ between machines). A cached `.app`/`.apk` with the same fingerprint is installed and launched without compiling. Debug builds load JS from Metro, so JS-only branches start in seconds. If the cache is empty but the main worktree has a fresh build with the same fingerprint, that build seeds the cache.
- On a cache miss it clones `ios/Pods`, runs `pod install` with `USE_CCACHE=1`, and builds with `CCACHE_BASEDIR=$HOME` + `CCACHE_NOHASHDIR=1` (Android: `CMAKE_*_COMPILER_LAUNCHER=ccache`, plus Gradle's own build cache), then caches the artifact for the next worktree.

## Steps

1. Read the project's agent instructions (`CLAUDE.md`, `AGENTS.md`) and `package.json` for required codegen/compile steps after install (e.g. GraphQL codegen, compile-to-JS languages, CSS builds) and pass them in order:
   ```bash
   RNWT_POST_SETUP="yarn codegen && yarn build:js" $S setup
   ```
   Skip `setup` when the worktree is already installed and the lockfile has not changed; just run the compile steps.
2. Metro: `$S metro-status`
   - `here <pid>`: reuse it.
   - `other <pid> <dir>`: Metro from another worktree. Cached apps use the default port, so stop it with `kill <pid>` and tell the user which directory's Metro was stopped.
   - `free`: start Metro in a new Terminal window so it keeps running:
     ```bash
     osascript -e "tell application \"Terminal\" to do script \"cd '$(git rev-parse --show-toplevel)' && yarn start\""
     ```
     Use the project's own start script.
3. App: `$S run ios` and/or `$S run android`. With simlock installed, each worktree leases its own slim simulator / emulator (renewed on every run); do not run `xcrun simctl` or `adb` against other devices. Native builds can take minutes: run them in the background if your agent supports it, otherwise use a long timeout (10+ minutes), and wait for completion.
   - Report whether the log said `cache hit` or `cache miss`.
   - After changing native code, or if a cached build looks wrong, force a rebuild with `$S build <ios|android>`.
   - `$S device <ios|android>` prints this worktree's device (UDID / serial) for screenshots or tests. With simlock, Android devices sit on simlock's adb server: use `simlock adb -s <serial>`.
4. When the user is done with the worktree (or asks to free memory), run `$S release`.

## Configuration

Set these environment variables when the defaults do not fit:

| Variable | Default |
| --- | --- |
| `RNWT_POST_SETUP` | none |
| `RNWT_COPY_FILES` | `.env ios/.xcode.env.local android/local.properties` |
| `RNWT_EXTRA_PATHS` | none (add local native packages, e.g. `packages`) |
| `RNWT_IOS_CMD` | `<pm> run ios --no-packager` |
| `RNWT_ANDROID_CMD` | `<pm> run android --no-packager` |
| `RNWT_METRO_PORT` | `8081` |
| `RNWT_CACHE_DIR` | `~/Library/Caches/rn-worktree-run/<repo>` |
| `RNWT_DEVICES` | `auto` (simlock when installed) / `simlock` / `local` |
| `RNWT_IOS_MODEL`, `RNWT_ANDROID_MODEL` | simlock defaults |
| `RNWT_LEASE_TTL` | `4h` |
| `RNWT_SLIM` | `1` (slim devices the script starts with simslim / avdslim when installed) |
| `RNWT_AVDSLIM_ARGS` | `--skip=location` |
| `RNWT_LEASE_ARGS` | none (e.g. `--mode full`, `--except photos,web` if slim breaks a feature) |

## Notes

- If simlock is on PATH but fails to run (e.g. a mise/asdf shim in a repo that pins a Node version without simlock), the script stops instead of falling back to local devices. Install simlock independent of project Node versions (`mise use -g npm:simlock`) rather than wrapping it per session.
- Without simlock (`RNWT_DEVICES=local`), iOS boots the first available iPhone simulator if none is booted and Android starts the first AVD if no device is connected.
- Newly leased or started Android emulators get `avdslim on` (Google bloat packages disabled, location kept). If a test needs stock services, run `avdslim off <serial>` with `ANDROID_ADB_SERVER_PORT` from the lease.
- simlock slim mode turns off iOS services such as Siri, Spotlight, iCloud, Photos and web. If a feature under test needs one, pass `RNWT_LEASE_ARGS="--except <name>"` (or `--mode full`) and `$S release` first so the next run leases a fresh device.
- Native inputs outside the fingerprint (ignored files, Xcode/NDK upgrades) require `build`.
- The first worktree build still fills ccache. Report actual timings and `ccache -s` hits as facts, not assumptions.
- On failure, report the real error. If Pods fail right after cloning, `rm -rf ios/Pods` and run `$S run ios` once more.
