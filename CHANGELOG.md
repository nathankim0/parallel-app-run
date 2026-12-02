# Changelog

## Unreleased

## v1.0.0 (2026-12-02)

### Changed
- Renamed from `rn-worktree-run` to `parallel-app-run`: skill, script (`scripts/parallel-app-run.sh`), plugin, and repository. Settings are now `PAR_*`; the old `RNWT_*` names keep working. The cache folder moves to `~/Library/Caches/parallel-app-run/<repo>` on first use, and existing simlock leases carry over.
- Fingerprints now include the project type and any custom build command, so the first run after upgrading builds once.

### Added
- Flutter, native Android (Gradle) and native iOS (Xcode) projects, detected automatically (`PAR_PROJECT` to override). For these the script builds, then installs and launches the result itself.
- Expo: `expo run:*` scripts get `--no-bundler` and `--device`; scripts that only start the dev server (`expo start --android`, the create-expo-app default) are replaced with `npx expo run:<platform>`. Projects before `expo prebuild` keep a native-only fingerprint.
- Native iOS picks the scheme named after the `.xcodeproj` / `.xcworkspace` and skips CocoaPods schemes; `PAR_IOS_SCHEME` overrides it. The scheme and Android module are part of the fingerprint.
- Android builds target only the device's ABI (`--active-arch-only` for React Native, `--target-platform` for Flutter; `PAR_ANDROID_ABI=all` turns it off). Cached APKs are keyed by the ABIs they contain, so a build for one ABI is never installed on a device of another.
- `plan <ios|android> [abi]`: project type, fingerprint, cache hit or miss, and build command, without side effects.
- `stats`: run log with hit rate, median hit and build times, failures, ccache hits during builds, and cache size.
- `doctor`: checks APFS, ccache hit rate, simlock / simslim / avdslim, Gradle build and configuration cache, Android SDK, Xcode and CocoaPods.
- `warm <ios|android>`: build and cache without a device (Flutter and native projects).
- `PAR_CACHE_KEEP` to change how many builds are kept per platform.
- `CCACHE_SLOPPINESS` defaults to the list React Native uses for Xcode, so clang module and PCH builds can hit.
- Device-free tests (`tests/smoke.sh`) and a macOS CI workflow running them with shellcheck.

### Fixed
- npm projects: CLI flags are passed after `--`, so `--no-packager` reaches the React Native CLI instead of npm.
- Android launch no longer fails on emulators without hardware keys (Android 15+): the script starts the launcher activity with `am start` and uses `monkey` only as a fallback.
- Two worktrees caching the same build at once no longer share a temporary folder.
- A failed copy into the cache no longer leaves a partial entry; a simlock lease without a device address stops the run instead of falling back to local devices.
- `doctor` no longer stops early when a setting is missing or `diskutil` fails.
- iOS fingerprints no longer change between runs: untracked files Xcode and CocoaPods create during builds (`xcshareddata/swiftpm/Package.resolved`, `xcuserdata`, `.DS_Store`) are left out. Before this, a React Native iOS build could miss the cache on every run.

## Before v1.0.0 (untagged, plugin version 0.2.0)

- `rn-worktree-run` skill: APFS-cloned dependencies, fingerprinted native build cache, shared ccache across worktrees (2026-10-23).
- Codex support next to Claude Code (2026-10-23).
- One slim simulator / emulator per worktree through simlock, with simslim and avdslim support (2026-11-27).
- Stop with a clear error when simlock is on PATH but cannot run (2026-12-02).
