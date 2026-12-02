#!/usr/bin/env bash
# parallel-app-run: run a mobile app from many git worktrees at once on macOS, fast.
# Works with React Native (and Expo), Flutter, native Android (Gradle) and native iOS (Xcode) projects.
#
#   setup                  Clone dependencies from the main worktree (APFS copy-on-write) and install
#   run <ios|android>      Install a cached debug build with the same fingerprint, or build, launch and cache it
#   build <ios|android>    Ignore the cache: build, launch and cache
#   warm <ios|android>     Build and cache without a device (Flutter and native projects)
#   plan <ios|android> [abi]  Show project type, fingerprint, cache status and build command; changes nothing
#   stats                  Cache hit rate, build times and cache size from this machine's run log
#   doctor                 Check the tools and project settings that make builds fast
#   device <ios|android>   Print this worktree's device (UDID / serial), leasing one from simlock if needed
#   release [ios|android]  Give this worktree's simlock devices back
#   metro-status           free | here <pid> | other <pid> <dir>   (React Native)
#   fingerprint <ios|android>
#
# Environment overrides (all optional; the RNWT_* names from rn-worktree-run still work):
#   PAR_PROJECT          react-native | flutter | native (default: detected)
#   PAR_ANDROID_DIR      Gradle root (default: android/ if present, else the repo root)
#   PAR_IOS_DIR          Folder with the .xcworkspace / .xcodeproj (default: ios/ if present, else the repo root)
#   PAR_ANDROID_MODULE   Native Android app module (default: app)
#   PAR_IOS_SCHEME       Native iOS scheme (default: the first scheme xcodebuild lists)
#   PAR_ANDROID_ABI      auto (default: build only the device's ABI where the toolchain allows) | all
#   PAR_IOS_CMD          Build command for iOS (default depends on the project type)
#   PAR_ANDROID_CMD      Build command for Android (default depends on the project type)
#   PAR_POST_SETUP       Shell command run after install in `setup` (codegen, compile steps)
#   PAR_COPY_FILES       Untracked files copied from the main worktree in `setup`
#   PAR_EXTRA_PATHS      Extra paths that affect the native build of a React Native app (e.g. "packages")
#   PAR_METRO_PORT       Default: 8081
#   PAR_CACHE_DIR        Default: ~/Library/Caches/parallel-app-run/<repo-name>
#   PAR_CACHE_KEEP       Cached builds kept per platform (default: 6)
#   PAR_DEVICES          auto (default: simlock when installed) | simlock | local
#   PAR_IOS_MODEL / PAR_ANDROID_MODEL   simlock device model
#   PAR_LEASE_TTL        simlock lease length, renewed on every run (default: 4h)
#   PAR_LEASE_ARGS       Extra `simlock lease` arguments (e.g. "--mode full" or "--except photos,web")
#   PAR_SLIM             1 (default): slim devices this script starts with simslim / avdslim; 0 to skip
#   PAR_AVDSLIM_ARGS     `avdslim on` arguments (default: "--skip=location")
set -euo pipefail

NAME=parallel-app-run

# Accept the old RNWT_* names as aliases for PAR_*.
LEGACY_RNWT=""
while IFS= read -r v; do
  LEGACY_RNWT=1
  n="PAR_${v#RNWT_}"
  [ -n "${!n+x}" ] || export "$n=${!v}"
done < <(compgen -e | grep '^RNWT_' || true)

log() { printf '\033[1;34m[%s]\033[0m %s\n' "$NAME" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

HERE=$(git rev-parse --show-toplevel 2>/dev/null) || die "run this inside a git repository"
MAIN=$(git -C "$HERE" worktree list --porcelain | sed -n '1s/^worktree //p')
REPO_NAME=$(basename "$MAIN")
METRO_PORT=${PAR_METRO_PORT:-8081}

CACHE_DIR=${PAR_CACHE_DIR:-$HOME/Library/Caches/$NAME/$REPO_NAME}
OLD_CACHE_DIR=$HOME/Library/Caches/rn-worktree-run/$REPO_NAME
if [ -z "${PAR_CACHE_DIR:-}" ] && [ ! -e "$CACHE_DIR" ] && [ -d "$OLD_CACHE_DIR" ]; then
  mkdir -p "$(dirname "$CACHE_DIR")" && mv "$OLD_CACHE_DIR" "$CACHE_DIR" 2>/dev/null || true
fi
RUN_LOG=$CACHE_DIR/runs.tsv

# ---------------------------------------------------------------- project

detect_project() {
  if [ -n "${PAR_PROJECT:-}" ]; then echo "$PAR_PROJECT"; return; fi
  if [ -f "$HERE/pubspec.yaml" ] && grep -qE '^[[:space:]]*sdk:[[:space:]]*flutter' "$HERE/pubspec.yaml"; then
    echo flutter
  elif { [ -f "$HERE/package.json" ] && grep -qE '"(react-native|expo)"[[:space:]]*:[[:space:]]*"' "$HERE/package.json"; } \
    || [ -d "$HERE/node_modules/react-native" ] || { [ -n "$LEGACY_RNWT" ] && [ -f "$HERE/package.json" ]; }; then
    echo react-native
  else
    echo native
  fi
}
PROJECT=$(detect_project)
case $PROJECT in react-native | flutter | native) ;; *) die "PAR_PROJECT must be react-native, flutter or native" ;; esac

first_dir() { local d; for d in "$@"; do [ -d "$HERE/$d" ] && { echo "$d"; return; }; done; echo .; }
has_xcode_project() { compgen -G "$HERE/$1/*.xcworkspace" >/dev/null || compgen -G "$HERE/$1/*.xcodeproj" >/dev/null; }

ANDROID_DIR=${PAR_ANDROID_DIR:-}
IOS_DIR=${PAR_IOS_DIR:-}
# React Native keeps its native folders in android/ and ios/, even before Expo prebuild creates them.
if [ "$PROJECT" = react-native ]; then ANDROID_DIR=${ANDROID_DIR:-android} IOS_DIR=${IOS_DIR:-ios}; fi
if [ -z "$ANDROID_DIR" ]; then
  ANDROID_DIR=.
  for d in android androidApp; do
    if compgen -G "$HERE/$d/settings.gradle*" >/dev/null; then ANDROID_DIR=$d; break; fi
  done
fi
if [ -z "$IOS_DIR" ]; then
  IOS_DIR=$(first_dir ios iosApp)
  has_xcode_project "$IOS_DIR" || { has_xcode_project . && IOS_DIR=.; }
fi
ANDROID_ROOT=$HERE/$ANDROID_DIR
IOS_ROOT=$HERE/$IOS_DIR
ANDROID_MODULE=${PAR_ANDROID_MODULE:-app}

if [ -f "$HERE/yarn.lock" ]; then PM=yarn
elif [ -f "$HERE/pnpm-lock.yaml" ]; then PM=pnpm
elif [ -f "$HERE/bun.lock" ] || [ -f "$HERE/bun.lockb" ]; then PM=bun
else PM=npm; fi

# Share C/C++/ObjC compile results across worktrees whose absolute paths differ.
if command -v ccache >/dev/null 2>&1; then
  export CCACHE_BASEDIR=${CCACHE_BASEDIR:-$HOME} CCACHE_NOHASHDIR=${CCACHE_NOHASHDIR:-1} CCACHE_MAXSIZE=${CCACHE_MAXSIZE:-20G}
  # Same list React Native's Xcode ccache config uses; without it clang module and PCH builds rarely hit.
  export CCACHE_SLOPPINESS=${CCACHE_SLOPPINESS:-clang_index_store,file_stat_matches,include_file_ctime,include_file_mtime,ivfsoverlay,pch_defines,modules,system_headers,time_macros}
  export USE_CCACHE=1 CMAKE_C_COMPILER_LAUNCHER=ccache CMAKE_CXX_COMPILER_LAUNCHER=ccache
fi

check_platform() { case $1 in ios | android) ;; *) die "platform must be ios or android" ;; esac; }

# ---------------------------------------------------------------- fingerprint

# Paths whose content ends up in the installed binary. React Native debug builds load JS from Metro,
# so only native inputs count; Flutter and native apps compile all their code into the binary.
native_paths() {
  local platform=$1
  NATIVE_PATHS=()
  if [ "$PROJECT" = react-native ]; then
    NATIVE_PATHS=(package.json yarn.lock pnpm-lock.yaml package-lock.json bun.lock bun.lockb
      patches .yarn/patches app.json app.config.js app.config.ts react-native.config.js)
    # shellcheck disable=SC2206
    if [ -n "${PAR_EXTRA_PATHS:-}" ]; then NATIVE_PATHS+=(${PAR_EXTRA_PATHS}); fi
    if [ "$platform" = ios ]; then
      NATIVE_PATHS+=("$IOS_DIR" ":(exclude)$IOS_DIR/Podfile.lock" Gemfile Gemfile.lock)
    else
      NATIVE_PATHS+=("$ANDROID_DIR")
    fi
    return
  fi
  NATIVE_PATHS=(. ':(exclude)*.md' ':(exclude)docs' ':(exclude).github' ':(exclude)fastlane')
  [ "$PROJECT" = flutter ] && NATIVE_PATHS+=(':(exclude)test' ':(exclude)integration_test')
  if [ "$platform" = ios ]; then
    NATIVE_PATHS+=(":(exclude)$IOS_DIR/Podfile.lock")
    [ "$ANDROID_DIR" = . ] || NATIVE_PATHS+=(":(exclude)$ANDROID_DIR")
  else
    [ "$IOS_DIR" = . ] || NATIVE_PATHS+=(":(exclude)$IOS_DIR")
  fi
}

# Untracked files Xcode, CocoaPods and the OS create and delete during builds. Counting them made the
# fingerprint change between runs; a committed Package.resolved still counts.
GENERATED_UNTRACKED='(^|/)(xcuserdata/|xcshareddata/(swiftpm/|IDEWorkspaceChecks\.plist|WorkspaceSettings\.xcsettings)|\.DS_Store$)'
hash_untracked() {
  (cd "$1" && git ls-files -o --exclude-standard -z -- "${NATIVE_PATHS[@]}" 2>/dev/null \
    | { grep -zvE "$GENERATED_UNTRACKED" || true; } | xargs -0 shasum 2>/dev/null || true)
}

# Hash of tracked inputs + uncommitted changes + untracked files + .env + a custom build command.
# Podfile.lock is excluded: its checksums differ between machines.
fingerprint() {
  local dir=$1 platform=$2 cmd_var
  native_paths "$platform"
  if [ "$platform" = ios ]; then cmd_var=PAR_IOS_CMD; else cmd_var=PAR_ANDROID_CMD; fi
  {
    echo "$PROJECT $platform ${!cmd_var:-} ${PAR_IOS_SCHEME:-} $ANDROID_MODULE"
    git -C "$dir" ls-files -s -- "${NATIVE_PATHS[@]}" 2>/dev/null
    git -C "$dir" diff HEAD --binary -- "${NATIVE_PATHS[@]}" 2>/dev/null
    hash_untracked "$dir"
    if [ -f "$dir/.env" ]; then shasum <"$dir/.env"; fi
  } | shasum | cut -c1-16
}

newest_native_mtime() {
  local dir=$1 platform=$2
  native_paths "$platform"
  (cd "$dir" && git ls-files -z -- "${NATIVE_PATHS[@]}" 2>/dev/null | xargs -0 stat -f %m 2>/dev/null | sort -n | tail -1)
  if [ -f "$dir/.env" ]; then stat -f %m "$dir/.env"; fi
}

# ---------------------------------------------------------------- artifacts and cache

# Newest debug build output of a worktree: .apk for Android, simulator .app for iOS.
built_artifact() {
  local dir=$1 platform=$2 d wp app root
  if [ "$platform" = android ]; then
    if [ "$PROJECT" = flutter ]; then
      ls -t "$dir"/build/app/outputs/flutter-apk/*debug*.apk 2>/dev/null | head -1 || true
    else
      root=$dir/$ANDROID_DIR/$ANDROID_MODULE/build/outputs/apk
      [ -d "$root" ] || return 0
      find "$root" -name '*debug*.apk' ! -name '*androidTest*' -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1 || true
    fi
    return 0
  fi
  if [ "$PROJECT" = flutter ]; then
    ls -dt "$dir"/build/ios/iphonesimulator/*.app 2>/dev/null | head -1 || true
    return 0
  fi
  for d in "$HOME"/Library/Developer/Xcode/DerivedData/*; do
    wp=$(plutil -extract WorkspacePath raw "$d/info.plist" 2>/dev/null) || continue
    [ "$(dirname "$wp")" -ef "$dir/$IOS_DIR" ] || continue
    app=$(ls -dt "$d"/Build/Products/*-iphonesimulator/*.app 2>/dev/null | head -1)
    [ -n "$app" ] && { echo "$app"; return 0; }
  done
  return 0
}

# ABIs packed in an APK ("any" when it has no native libraries).
apk_abis() {
  local abis
  abis=$(unzip -Z1 "$1" 'lib/*/*' 2>/dev/null | awk -F/ 'NF>=3 && $2!="" {print $2}' | sort -u | paste -sd+ - || true)
  echo "${abis:-any}"
}

# Cache an artifact only if it is newer than every native input of the worktree that built it.
save_from() {
  local dir=$1 platform=$2 art fp newest dest tmp
  art=$(built_artifact "$dir" "$platform")
  [ -n "$art" ] || return 1
  newest=$(newest_native_mtime "$dir" "$platform" | sort -n | tail -1)
  [ "$(stat -f %m "$art")" -ge "${newest:-0}" ] || { log "$platform build in $dir is older than its sources; not caching"; return 1; }
  fp=$(fingerprint "$dir" "$platform")
  dest="$CACHE_DIR/$platform-$fp"
  [ "$platform" = android ] && dest="$dest-$(apk_abis "$art")"
  tmp="$dest.tmp.$$"
  rm -rf "$tmp" && mkdir -p "$tmp"
  cp -cR "$art" "$tmp/" || { rm -rf "$tmp"; log "could not copy $art into the cache"; return 1; }
  rm -rf "$dest" && mv "$tmp" "$dest"
  log "cached: $dest"
  cache_list "$platform" | tail -n +$((${PAR_CACHE_KEEP:-6} + 1)) | while read -r old; do rm -rf "$old"; done
}

# Cache entries of a platform, newest first.
cache_list() {
  local d
  for d in "$CACHE_DIR/$1"-*; do
    [ -d "$d" ] || continue
    case $d in *.tmp | *.tmp.*) continue ;; esac
    printf '%s\t%s\n' "$(stat -f %m "$d")" "$d"
  done | sort -rn | cut -f2-
}

# Cached builds for this worktree's fingerprint, best match first. Android entries must contain DEVICE_ABI.
cache_entries() {
  local platform=$1 fp=$2 d abis
  for d in "$CACHE_DIR/$platform-$fp" "$CACHE_DIR/$platform-$fp"-*; do
    [ -d "$d" ] || continue
    case $d in *.tmp | *.tmp.*) continue ;; esac
    if [ "$platform" = android ] && [ -n "${DEVICE_ABI:-}" ]; then
      abis=${d#"$CACHE_DIR/$platform-$fp"}
      abis=${abis#-}
      case "+$abis+" in "++" | "+any+" | *"+$DEVICE_ABI+"*) ;; *) continue ;; esac
    fi
    ls -d "$d"/*.app "$d"/*.apk 2>/dev/null | head -1
  done
}

cached_artifact() {
  local platform=$1 fp hit
  fp=$(fingerprint "$HERE" "$platform")
  hit=$(cache_entries "$platform" "$fp" | head -1)
  if [ -z "$hit" ] && [ "$HERE" != "$MAIN" ] && [ "$(fingerprint "$MAIN" "$platform")" = "$fp" ]; then
    save_from "$MAIN" "$platform" || true
    hit=$(cache_entries "$platform" "$fp" | head -1)
  fi
  [ -n "$hit" ] || return 1
  touch "$(dirname "$hit")"
  echo "$hit"
}

# ---------------------------------------------------------------- devices

# A version manager can leave a simlock shim on PATH that fails inside a project pinning another Node
# (mise: "No version is set for shim: simlock"). Treat that as installed but broken, never as absent:
# falling back to local devices would drive simulators that other agents hold.
simlock_runs() { simlock --version >/dev/null 2>&1; }
simlock_broken() {
  die "simlock is on PATH but does not run here ($(simlock --version 2>&1 | head -1)). Install it independent of the project's Node, e.g. \`mise use -g npm:simlock\`, or set PAR_DEVICES=local"
}

use_simlock() {
  case ${PAR_DEVICES:-auto} in
    simlock) command -v simlock >/dev/null 2>&1 || die "PAR_DEVICES=simlock but simlock is not installed"; simlock_runs || simlock_broken; return 0 ;;
    local) return 1 ;;
    *) command -v simlock >/dev/null 2>&1 || return 1; simlock_runs || simlock_broken; return 0 ;;
  esac
}

json_get() { plutil -extract "$1" raw -o - - 2>/dev/null || true; }

# One simlock lease per worktree and platform, stored in the worktree's own git dir.
lease_file() {
  local gitdir
  gitdir=$(git -C "$HERE" rev-parse --absolute-git-dir)
  [ -f "$gitdir/rnwt-lease-$1.json" ] && [ ! -f "$gitdir/par-lease-$1.json" ] && mv "$gitdir/rnwt-lease-$1.json" "$gitdir/par-lease-$1.json"
  echo "$gitdir/par-lease-$1.json"
}
lease_agent() { echo "${2:-par}-$REPO_NAME-$(printf '%s' "$HERE" | shasum | cut -c1-8)-$1"; }

# Sets DEVICE to the leased device address (iOS UDID / Android serial) and exports the lease environment.
simlock_device() {
  local platform=$1 file id leases model json agent
  file=$(lease_file "$platform")
  leases=$(simlock list --leases 2>/dev/null || echo '[]')
  if [ -f "$file" ]; then
    id=$(json_get lease.id <"$file")
    if [ -n "$id" ] && printf '%s' "$leases" | grep -q "\"$id\"" \
      && simlock lease renew "$id" --ttl "${PAR_LEASE_TTL:-4h}" >/dev/null 2>&1; then
      export_lease_env "$file"
      DEVICE=$(json_get device.address <"$file")
      [ -n "$DEVICE" ] || die "simlock lease has no device address; see $file"
      return 0
    fi
    rm -f "$file"
  fi
  # A lease left without its file (deleted git dir state) would block a new request.
  for agent in "$(lease_agent "$platform")" "$(lease_agent "$platform" rnwt)"; do
    id=$(printf '%s' "$leases" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const l=JSON.parse(s).find(x=>x.requesterId===process.argv[1]);process.stdout.write(l?l.id:"")})' "$agent" 2>/dev/null || true)
    [ -z "$id" ] || simlock release "$id" >/dev/null 2>&1 || true
  done
  if [ "$platform" = ios ]; then model=${PAR_IOS_MODEL:-}; else model=${PAR_ANDROID_MODEL:-}; fi
  log "leasing $platform device from simlock (first boot can take a few minutes)"
  # shellcheck disable=SC2086
  json=$(simlock lease --platform "$platform" ${model:+--device "$model"} --agent-id "$(lease_agent "$platform")" \
    --detach --ttl "${PAR_LEASE_TTL:-4h}" --label "$REPO_NAME:$(basename "$HERE")" ${PAR_LEASE_ARGS:-}) || die "simlock lease failed"
  printf '%s\n' "$json" >"$file"
  export_lease_env "$file"
  DEVICE=$(json_get device.address <"$file")
  [ -n "$DEVICE" ] || die "simlock lease has no device address; see $file"
  log "leased $(json_get device.spec.model <"$file") ($(json_get device.mode <"$file")) $DEVICE"
  [ "$platform" = android ] && slim_android "$DEVICE"
  return 0
}

# Guest-side slimming for a freshly started emulator (packages persist in the device's data).
slim_android() {
  [ "${PAR_SLIM:-1}" = 1 ] && command -v avdslim >/dev/null 2>&1 || return 0
  log "avdslim on $1 ${PAR_AVDSLIM_ARGS:---skip=location}"
  # shellcheck disable=SC2086
  avdslim on "$1" ${PAR_AVDSLIM_ARGS:---skip=location} >/dev/null 2>&1 || log "avdslim failed on $1; continuing"
}

export_lease_env() {
  local port
  if [ -n "$(json_get environment.SIMLOCK_IOS_DEVICE_SET <"$1")" ]; then
    die "simlock leased a simulator outside Xcode's device set; run: simlock config set drivers.ios.deviceSet default && simlock daemon stop && simlock daemon start, then $0 release ios"
  fi
  port=$(json_get environment.ANDROID_ADB_SERVER_PORT <"$1")
  if [ -n "$port" ]; then export ANDROID_ADB_SERVER_PORT=$port; fi
}

DEVICE=""
DEVICE_ABI=""
pick_device() {
  DEVICE=""
  if use_simlock; then simlock_device "$1"; fi
  export PAR_DEVICE=$DEVICE RNWT_DEVICE=$DEVICE
}

# pick_device, then make sure the device is booted and DEVICE / DEVICE_ABI are known.
prepare_device() {
  local platform=$1
  [ "$platform" = ios ] || command -v adb >/dev/null 2>&1 || PATH="$(sdk_dir)/platform-tools:$PATH"
  pick_device "$platform"
  if [ "$platform" = ios ]; then
    if [ -z "$DEVICE" ]; then
      ensure_simulator
      DEVICE=$(xcrun simctl list devices booted | grep -m1 -oE '[0-9A-F-]{36}' || true)
    fi
    open_simulator_app
  else
    if [ -z "$DEVICE" ]; then
      ensure_android_device
      DEVICE=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
    fi
    DEVICE_ABI=$(adb -s "$DEVICE" shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r' || true)
  fi
  export PAR_DEVICE=$DEVICE RNWT_DEVICE=$DEVICE
}

cmd_release() {
  local platform file id
  for platform in ${1:-ios android}; do
    file=$(lease_file "$platform")
    [ -f "$file" ] || continue
    id=$(json_get lease.id <"$file")
    simlock release "$id" >/dev/null 2>&1 || true
    rm -f "$file"
    log "released $platform lease $id"
  done
}

ensure_simulator() {
  if ! xcrun simctl list devices booted | grep -q Booted; then
    local udid
    udid=$(xcrun simctl list devices available | grep -m1 'iPhone' | grep -oE '[0-9A-F-]{36}') || die "no available iPhone simulator"
    if [ "${PAR_SLIM:-1}" = 1 ] && command -v simslim >/dev/null 2>&1; then
      log "booting simulator $udid slim (simslim)"
      simslim on "$udid" >/dev/null 2>&1 || log "simslim failed; booting stock"
      xcrun simctl bootstatus "$udid" -b >/dev/null
    else
      log "booting simulator $udid"
      xcrun simctl boot "$udid"
    fi
  fi
}

open_simulator_app() { open "$(xcode-select -p)/Applications/Simulator.app" 2>/dev/null || open -a Simulator 2>/dev/null || true; }

sdk_dir() { echo "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"; }

ensure_android_device() {
  local started_avd=""
  command -v adb >/dev/null 2>&1 || PATH="$(sdk_dir)/platform-tools:$PATH"
  adb start-server >/dev/null
  if ! adb devices | sed 1d | grep -q 'device$'; then
    local emulator avd
    emulator="$(sdk_dir)/emulator/emulator"
    avd=$("$emulator" -list-avds | head -1)
    [ -n "$avd" ] || die "no connected device and no AVD"
    started_avd=$avd
    log "starting emulator $avd"
    nohup "$emulator" -avd "$avd" >/dev/null 2>&1 &
    adb wait-for-device
  fi
  until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do sleep 2; done
  if [ -n "${started_avd:-}" ]; then slim_android "$(adb devices | awk 'NR>1 && $1 ~ /^emulator-/ {print $1; exit}')"; fi
}

apk_package() {
  local aapt2
  aapt2=$(command -v aapt2 || ls -d "$(sdk_dir)"/build-tools/*/aapt2 2>/dev/null | sort -V | tail -1)
  [ -n "$aapt2" ] || die "aapt2 not found in Android build-tools"
  "$aapt2" dump packagename "$1"
}

# Start the launcher activity. `monkey` aborts on emulators without hardware keys (Android 15+), so it is only a fallback.
launch_android() {
  local activity
  activity=$(adb -s "$DEVICE" shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER "$1" 2>/dev/null | tr -d '\r' | tail -1)
  if [[ $activity == */* ]]; then
    adb -s "$DEVICE" shell am start -n "$activity" >/dev/null
  else
    adb -s "$DEVICE" shell monkey --pct-syskeys 0 -p "$1" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  fi
}

install_and_launch() {
  local platform=$1 art=$2 id
  if [ "$platform" = ios ]; then
    id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$art/Info.plist")
    xcrun simctl install "${DEVICE:-booted}" "$art"
    xcrun simctl launch "${DEVICE:-booted}" "$id"
  else
    id=$(apk_package "$art")
    adb -s "$DEVICE" install -r "$art"
    [ "$PROJECT" = react-native ] && adb -s "$DEVICE" reverse tcp:"$METRO_PORT" tcp:"$METRO_PORT"
    launch_android "$id"
  fi
  if [ "$PROJECT" = flutter ]; then log "hot reload: flutter attach -d $DEVICE"; fi
  return 0
}

# ---------------------------------------------------------------- build commands

pkg_script() { [ -f "$HERE/package.json" ] && node -e 'const s=require(process.argv[1]).scripts||{};process.stdout.write(s[process.argv[2]]||"")' "$HERE/package.json" "$1" 2>/dev/null || true; }

flutter_abi() { case $1 in arm64-v8a) echo android-arm64 ;; x86_64) echo android-x64 ;; armeabi-v7a) echo android-arm ;; esac; }

# Command substitutions do not exit the script, so these return 1 and callers check it.
xcode_container() {
  local ws proj
  ws=$(compgen -G "$IOS_ROOT/*.xcworkspace" | head -1 || true)
  proj=$(compgen -G "$IOS_ROOT/*.xcodeproj" | head -1 || true)
  if [ -n "$ws" ]; then echo "-workspace $(printf %q "$ws")"
  elif [ -n "$proj" ]; then echo "-project $(printf %q "$proj")"
  else log "ERROR: no .xcworkspace or .xcodeproj in $IOS_ROOT (set PAR_IOS_DIR)"; return 1; fi
}

# PAR_IOS_SCHEME, else the scheme named after the .xcodeproj or .xcworkspace, else the first that is not a pod.
xcode_scheme() {
  [ -n "${PAR_IOS_SCHEME:-}" ] && { echo "$PAR_IOS_SCHEME"; return 0; }
  local container json key i name names="" want f
  container=$(xcode_container) || return 1
  json=$(eval "xcodebuild -list -json $container" 2>/dev/null) || { log "ERROR: xcodebuild -list failed; set PAR_IOS_SCHEME"; return 1; }
  for key in workspace project; do
    i=0
    while name=$(printf '%s' "$json" | plutil -extract "$key.schemes.$i" raw -o - - 2>/dev/null); do
      names="$names$name"$'\n'; i=$((i + 1))
    done
    [ -n "$names" ] && break
  done
  [ -n "$names" ] || { log "ERROR: no scheme found; set PAR_IOS_SCHEME"; return 1; }
  for f in "$IOS_ROOT"/*.xcodeproj "$IOS_ROOT"/*.xcworkspace; do
    [ -e "$f" ] || continue
    want=$(basename "${f%.*}")
    if printf '%s' "$names" | grep -qxF -- "$want"; then echo "$want"; return 0; fi
  done
  printf '%s' "$names" | grep -v '^Pods' | head -1 | grep . || printf '%s' "$names" | head -1
}

# The command that builds (and, for React Native, installs and launches) a debug app.
build_cmd() {
  local platform=$1 user script base flags sep=""
  if [ "$platform" = ios ]; then user=${PAR_IOS_CMD:-}; else user=${PAR_ANDROID_CMD:-}; fi
  if [ -n "$user" ]; then echo "$user"; return 0; fi
  case $PROJECT in
    react-native)
      script=$(pkg_script "$platform")
      # Expo's default scripts (`expo start --android`) start the dev server instead of building.
      if grep -q '"expo"[[:space:]]*:[[:space:]]*"' "$HERE/package.json" 2>/dev/null \
        && ! [[ $script == *run-android* || $script == *run-ios* || $script == *"expo run"* ]]; then
        base="npx expo run:$platform"; script="expo run"
      else
        base="$PM run $platform"; [ "$PM" = npm ] && sep=" --"
      fi
      if [[ $script == *"expo run"* ]]; then
        # Expo builds only the device's ABI on its own and takes a UDID or adb serial with --device.
        flags="--no-bundler${DEVICE:+ --device $DEVICE}"
      elif [ "$platform" = ios ]; then
        flags="--no-packager${DEVICE:+ --udid $DEVICE}"
      else
        flags="--no-packager${DEVICE:+ --deviceId $DEVICE}"
        [ "${PAR_ANDROID_ABI:-auto}" = all ] || [[ $script == *--active-arch-only* ]] || flags="$flags --active-arch-only"
      fi
      echo "$base$sep $flags"
      ;;
    flutter)
      if [ "$platform" = ios ]; then
        echo "flutter build ios --simulator --debug"
      else
        local fa=""
        [ "${PAR_ANDROID_ABI:-auto}" = all ] || fa=$(flutter_abi "${DEVICE_ABI:-}")
        echo "flutter build apk --debug${fa:+ --target-platform $fa}"
      fi
      ;;
    native)
      if [ "$platform" = ios ]; then
        local dest="generic/platform=iOS Simulator" container scheme
        [ -n "$DEVICE" ] && dest="id=$DEVICE"
        container=$(xcode_container) || return 1
        scheme=$(xcode_scheme) || return 1
        echo "xcodebuild $container -scheme $(printf %q "$scheme") -configuration Debug -sdk iphonesimulator -destination $(printf %q "$dest") -quiet build"
      else
        echo "cd $(printf %q "$ANDROID_ROOT") && ./gradlew :$ANDROID_MODULE:assembleDebug"
      fi
      ;;
  esac
}

ensure_pods() {
  [ -f "$IOS_ROOT/Podfile" ] || return 0
  [ "$HERE" = "$MAIN" ] || clone "$MAIN/$IOS_DIR/Pods" "$IOS_ROOT/Pods"
  local stamp
  stamp="$HERE|${USE_CCACHE:-0}|$(cat "$IOS_ROOT/Podfile" "$IOS_ROOT/Podfile.lock" "$HERE/package.json" 2>/dev/null | shasum)"
  [ "$(cat "$IOS_ROOT/Pods/.par-pod-stamp" 2>/dev/null || cat "$IOS_ROOT/Pods/.rnwt-pod-stamp" 2>/dev/null)" = "$stamp" ] && return 0
  log "pod install (USE_CCACHE=${USE_CCACHE:-0})"
  if [ -f "$HERE/Gemfile" ] && grep -q cocoapods "$HERE/Gemfile"; then
    (cd "$IOS_ROOT" && bundle exec pod install)
  else
    (cd "$IOS_ROOT" && pod install)
  fi
  echo "$stamp" >"$IOS_ROOT/Pods/.par-pod-stamp"
}

# Build; React Native's CLI also installs and launches. Other project types launch here unless $2 = nolaunch.
native_build() {
  local platform=$1 launch=${2:-launch} cmd art
  cd "$HERE"
  if [ "$platform" = ios ] && [ "$PROJECT" != flutter ]; then ensure_pods; fi
  cmd=$(build_cmd "$platform") || exit 1
  log "build: $cmd"
  eval "$cmd"
  cd "$HERE"
  save_from "$HERE" "$platform" || log "build artifact not found; not cached"
  if [ "$PROJECT" != react-native ] && [ "$launch" = launch ]; then
    art=$(built_artifact "$HERE" "$platform")
    [ -n "$art" ] || die "build finished but no $platform debug artifact was found"
    install_and_launch "$platform" "$art"
  fi
}

# ---------------------------------------------------------------- run log

ccache_counts() {
  command -v ccache >/dev/null 2>&1 || { echo "0 0"; return; }
  ccache --print-stats 2>/dev/null | awk '$1=="direct_cache_hit"||$1=="preprocessed_cache_hit"{h+=$2} $1=="cache_miss"{m+=$2} END{print h+0, m+0}'
}

RUN_START=0 RUN_RESULT="" RUN_PLATFORM="" CC_START="0 0"
start_run_log() {
  RUN_PLATFORM=$1 RUN_RESULT=$2 RUN_START=$(date +%s) CC_START=$(ccache_counts)
  trap finish_run_log EXIT
}
finish_run_log() {
  local status=$? end h0 m0 h1 m1
  end=$(date +%s)
  read -r h0 m0 <<<"$CC_START"
  read -r h1 m1 <<<"$(ccache_counts)"
  mkdir -p "$CACHE_DIR"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$end" "$(basename "$HERE")" "$RUN_PLATFORM" "$RUN_RESULT" \
    "$((end - RUN_START))" "$status" "$((h1 - h0))" "$((m1 - m0))" >>"$RUN_LOG"
  log "$RUN_RESULT $RUN_PLATFORM in $((end - RUN_START))s (exit $status)"
}

cmd_stats() {
  if [ ! -s "$RUN_LOG" ]; then
    echo "No runs recorded yet in $RUN_LOG"
  else
    echo "Runs in $RUN_LOG"
    printf '%-8s %5s %5s %6s %10s %10s %7s\n' platform runs hits hit% med_hit_s med_build_s failed
    local p
    for p in ios android; do
      awk -F'\t' -v p="$p" '
        $3==p && $4!="plan" { n++; if ($6!=0) f++; if ($4=="hit") { h++; hs[h]=$5 } else if ($6==0) { b++; bs[b]=$5 } }
        function med(a, k,   i, j, t) { for (i=2;i<=k;i++) { t=a[i]; for (j=i-1;j>0 && a[j]>t;j--) a[j+1]=a[j]; a[j+1]=t } return k ? a[int((k+1)/2)] : "-" }
        END { if (n) printf "%-8s %5d %5d %5.1f%% %10s %10s %7d\n", p, n, h, 100*h/n, med(hs,h), med(bs,b), f }' "$RUN_LOG"
    done
    awk -F'\t' '$4!="hit" {h+=$7; m+=$8} END { if (h+m) printf "ccache during builds: %d hits / %d misses (%.1f%%)\n", h, m, 100*h/(h+m) }' "$RUN_LOG"
    echo "Last runs:"
    tail -5 "$RUN_LOG" | awk -F'\t' '{ cmd="date -r " $1 " +%m-%d\\ %H:%M"; cmd | getline t; close(cmd); printf "  %s  %-24s %-8s %-6s %5ss  exit %s\n", t, $2, $3, $4, $5, $6 }'
  fi
  local n size
  n=$( { cache_list ios; cache_list android; } | wc -l | tr -d ' ')
  size=$(du -sh "$CACHE_DIR" 2>/dev/null | cut -f1 || echo 0)
  echo "Cached builds: $n in $CACHE_DIR ($size)"
}

# ---------------------------------------------------------------- doctor and plan

check() { printf '  %-5s %s\n' "$1" "$2"; }

gradle_prop() {
  local key=$1 f v=""
  for f in "$HOME/.gradle/gradle.properties" "$ANDROID_ROOT/gradle.properties"; do
    [ -f "$f" ] || continue
    v=$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$f" | tail -1 | cut -d= -f2- | tr -d '[:space:]') || true
    [ -n "$v" ] && { echo "$v"; return 0; }
  done
  return 0
}

cmd_doctor() {
  echo "Project: $PROJECT  (android: $ANDROID_DIR, ios: $IOS_DIR)"
  echo "Worktree: $HERE"
  echo "Main worktree: $MAIN"
  echo "Checks:"
  local dev fs
  dev=$(df "$HERE" 2>/dev/null | awk 'NR==2 {print $1}' || true)
  fs=$(diskutil info "$dev" 2>/dev/null | awk -F: '/File System Personality/ {gsub(/^ +/,"",$2); print $2}' || true)
  if [[ $fs == *APFS* ]]; then check ok "APFS volume: worktree clones take no extra space"; else check warn "volume is ${fs:-unknown}, not APFS: cp -c falls back to full copies"; fi

  if command -v ccache >/dev/null 2>&1; then
    local h m
    read -r h m <<<"$(ccache_counts)"
    if [ $((h + m)) -gt 300 ] && [ $((h * 100 / (h + m))) -lt 20 ]; then
      check warn "ccache hit rate $((h * 100 / (h + m)))% ($h/$((h + m))). Low rates are normal while it fills; if it stays low, run builds through this script (it sets CCACHE_BASEDIR, NOHASHDIR and SLOPPINESS) and check \`ccache -s -v\`"
    else
      check ok "ccache installed (lifetime $h hits / $m misses)"
    fi
  else
    check warn "ccache missing: brew install ccache (shares C/C++ compiles across worktrees)"
  fi

  if command -v simlock >/dev/null 2>&1; then
    if simlock_runs; then check ok "simlock: one device per worktree"; else check warn "simlock is on PATH but fails here; install it globally (mise use -g npm:simlock)"; fi
  else
    check info "simlock not installed: worktrees share the booted simulator / emulator (fine for one agent)"
  fi
  command -v simslim >/dev/null 2>&1 && check ok "simslim installed" || check info "simslim not installed (lighter iOS simulators)"
  command -v avdslim >/dev/null 2>&1 && check ok "avdslim installed" || check info "avdslim not installed (lighter Android emulators)"

  case $PROJECT in
    flutter) command -v flutter >/dev/null 2>&1 && check ok "flutter $(flutter --version 2>/dev/null | head -1 | awk '{print $2}')" || check warn "flutter not on PATH" ;;
    react-native) command -v node >/dev/null 2>&1 && check ok "node $(node -v)" || check warn "node not on PATH" ;;
  esac

  if [ -d "$ANDROID_ROOT" ] && compgen -G "$ANDROID_ROOT/settings.gradle*" >/dev/null; then
    [ -d "$(sdk_dir)" ] && check ok "Android SDK at $(sdk_dir)" || check warn "Android SDK not found (set ANDROID_HOME)"
    local v
    v=$(gradle_prop org.gradle.caching)
    [ "$v" = true ] && check ok "Gradle build cache on" || check warn "Gradle build cache off: add org.gradle.caching=true to $ANDROID_DIR/gradle.properties"
    v=$(gradle_prop org.gradle.configuration-cache)
    [ "$v" = true ] && check ok "Gradle configuration cache on" \
      || check info "Gradle configuration cache off: try org.gradle.configuration-cache=true (with ...configuration-cache.problems=warn first) to skip the configuration phase"
    if [ "$PROJECT" = react-native ]; then
      if [ "${PAR_ANDROID_ABI:-auto}" = all ]; then check info "PAR_ANDROID_ABI=all: debug builds compile every ABI"
      else check ok "debug builds compile only the device ABI (--active-arch-only)"; fi
    fi
  fi
  if has_xcode_project "$IOS_DIR"; then
    command -v xcodebuild >/dev/null 2>&1 && check ok "$(xcodebuild -version 2>/dev/null | head -1)" || check warn "xcodebuild missing"
    if [ -f "$IOS_ROOT/Podfile" ]; then command -v pod >/dev/null 2>&1 || [ -f "$HERE/Gemfile" ] && check ok "CocoaPods available" || check warn "pod not on PATH"; fi
  fi
  local n
  n=$( { cache_list ios; cache_list android; } | wc -l | tr -d ' ')
  check info "build cache: $n entries in $CACHE_DIR"
}

cmd_plan() {
  local platform=$1 fp main_fp file
  DEVICE_ABI=${2:-}
  echo "project:      $PROJECT"
  echo "platform:     $platform ($( [ "$platform" = ios ] && echo "$IOS_DIR" || echo "$ANDROID_DIR"))"
  fp=$(fingerprint "$HERE" "$platform")
  echo "fingerprint:  $fp"
  if [ "$HERE" != "$MAIN" ]; then
    main_fp=$(fingerprint "$MAIN" "$platform")
    if [ "$main_fp" = "$fp" ]; then echo "main:         same fingerprint (its build can seed the cache)"; else echo "main:         different fingerprint ($main_fp)"; fi
  fi
  local entries
  entries=$(cache_entries "$platform" "$fp" || true)
  if [ -n "$entries" ]; then
    echo "cache:        HIT"
    printf '%s\n' "$entries" | sed 's/^/              /'
  else
    echo "cache:        miss (a run builds natively)"
  fi
  file=$(git -C "$HERE" rev-parse --absolute-git-dir)/par-lease-$platform.json
  [ -f "$file" ] || file=${file%/par-lease-*}/rnwt-lease-$platform.json
  if [ -f "$file" ]; then DEVICE=$(json_get device.address <"$file"); echo "device:       $DEVICE (simlock lease)"; else echo "device:       chosen at run time"; fi
  local cmd
  cmd=$(build_cmd "$platform") || return 1
  echo "build:        $cmd"
}

# ---------------------------------------------------------------- setup and metro

clone() {
  local src=$1 dst=$2
  [ -e "$dst" ] || [ ! -e "$src" ] && return 0
  log "clone ${src#"$MAIN"/} (APFS copy-on-write)"
  mkdir -p "$(dirname "$dst")"
  cp -cR "$src" "$dst"
}

cmd_setup() {
  cd "$HERE"
  local f files
  files=${PAR_COPY_FILES:-.env .env.local local.properties ios/.xcode.env.local android/local.properties $ANDROID_DIR/local.properties}
  for f in $files; do
    [ -e "$HERE/$f" ] || [ ! -e "$MAIN/$f" ] || { mkdir -p "$(dirname "$HERE/$f")"; cp "$MAIN/$f" "$HERE/$f"; log "copy $f"; }
  done
  if [ "$HERE" != "$MAIN" ] && [ -f "$IOS_ROOT/Podfile" ]; then clone "$MAIN/$IOS_DIR/Pods" "$IOS_ROOT/Pods"; fi
  case $PROJECT in
    react-native)
      if [ "$HERE" != "$MAIN" ]; then
        clone "$MAIN/.yarn/cache" "$HERE/.yarn/cache"
        clone "$MAIN/.yarn/install-state.gz" "$HERE/.yarn/install-state.gz"
        if [ ! -e "$HERE/node_modules" ] && [ -e "$MAIN/node_modules" ]; then
          clone "$MAIN/node_modules" "$HERE/node_modules"
          # Native build outputs inside node_modules embed the main worktree path; drop them.
          find "$HERE/node_modules" -type d \( -path '*/android/build' -o -path '*/android/.cxx' -o -path '*/node_modules/.cache' \) -prune -exec rm -rf {} + 2>/dev/null || true
        fi
      fi
      $PM install
      ;;
    flutter)
      flutter pub get
      ;;
    native) ;;
  esac
  if [ -n "${PAR_POST_SETUP:-}" ]; then
    log "post-setup: $PAR_POST_SETUP"
    eval "$PAR_POST_SETUP"
  fi
}

cmd_metro_status() {
  local pid dir
  pid=$(lsof -nP -iTCP:"$METRO_PORT" -sTCP:LISTEN -t 2>/dev/null | head -1)
  [ -n "$pid" ] || { echo free; return; }
  dir=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')
  if [ "$dir" -ef "$HERE" ]; then echo "here $pid"; else echo "other $pid $dir"; fi
}

# ---------------------------------------------------------------- main

case ${1:-} in
  setup) cmd_setup ;;
  run)
    platform=${2:?platform}; check_platform "$platform"
    prepare_device "$platform"
    if art=$(cached_artifact "$platform"); then
      start_run_log "$platform" hit
      log "cache hit: $art (skipping native build)"
      install_and_launch "$platform" "$art"
    else
      start_run_log "$platform" miss
      log "cache miss: building $platform${DEVICE_ABI:+ for $DEVICE_ABI}"
      native_build "$platform"
    fi
    ;;
  build)
    check_platform "${2:?platform}"; prepare_device "$2"
    start_run_log "$2" build
    native_build "$2"
    ;;
  warm)
    check_platform "${2:?platform}"
    [ "$PROJECT" != react-native ] || die "warm needs a device for React Native (its CLI installs as it builds); use run"
    start_run_log "$2" warm
    native_build "$2" nolaunch
    ;;
  plan) check_platform "${2:?platform}"; cmd_plan "$2" "${3:-}" ;;
  stats) cmd_stats ;;
  doctor) cmd_doctor ;;
  device) check_platform "${2:?platform}"; pick_device "$2"; echo "${DEVICE:-local}" ;;
  release) cmd_release "${2:-}" ;;
  fingerprint) check_platform "${2:?platform}"; fingerprint "$HERE" "$2" ;;
  metro-status) cmd_metro_status ;;
  *) sed -n '2,16p' "$0"; exit 1 ;;
esac
