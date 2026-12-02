#!/usr/bin/env bash
# Device-free tests for parallel-app-run.sh: project detection, fingerprints, ABI-aware cache,
# build commands, run log, and RNWT_* compatibility. Run: tests/smoke.sh
set -uo pipefail

S="$(cd "$(dirname "$0")/.." && pwd)/skills/parallel-app-run/scripts/parallel-app-run.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME=$T/home PAR_DEVICES=local GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
mkdir -p "$HOME"
unset PAR_PROJECT PAR_IOS_CMD PAR_ANDROID_CMD PAR_CACHE_DIR RNWT_ANDROID_CMD RNWT_IOS_CMD 2>/dev/null || true

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
ne() { if [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "both [$2]"; fi; }
has() { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "[$3] not in: $2"; fi; }
hasnt() { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1" "[$3] found in: $2"; else ok "$1"; fi; }

new_repo() {
  local dir=$T/$1
  mkdir -p "$dir" && git -C "$dir" init -q -b main
  echo "$dir"
}
commit() { git -C "$1" add -A && git -C "$1" commit -qm "${2:-c}"; }
fake_apk() { # path abi...
  local out=$1 tmp
  shift
  tmp=$(mktemp -d)
  mkdir -p "$(dirname "$out")"
  echo x >"$tmp/AndroidManifest.xml"
  for abi in "$@"; do mkdir -p "$tmp/lib/$abi" && echo so >"$tmp/lib/$abi/libapp.so"; done
  (cd "$tmp" && zip -qr "$out" .)
  rm -rf "$tmp"
}

echo "React Native"
RN=$(new_repo rn)
cat >"$RN/package.json" <<'EOF'
{ "name": "rn", "scripts": { "android": "react-native run-android", "ios": "react-native run-ios" },
  "dependencies": { "react-native": "0.80.0" } }
EOF
mkdir -p "$RN/android/app" "$RN/ios/Rn.xcodeproj" "$RN/src"
echo "include ':app'" >"$RN/android/settings.gradle"
echo "// app" >"$RN/android/app/build.gradle"
echo "x" >"$RN/ios/Rn.xcodeproj/project.pbxproj"
echo "export default 1" >"$RN/src/App.js"
commit "$RN"
git -C "$RN" worktree add -q "$T/rn-wt" -b feature
WT=$T/rn-wt

out=$(cd "$WT" && "$S" plan android)
has "detects react-native" "$out" "project:      react-native"
has "npm passes CLI flags after --" "$out" "npm run android -- --no-packager --active-arch-only"
eq "same fingerprint in main and worktree" "$(cd "$WT" && "$S" fingerprint android)" "$(cd "$RN" && "$S" fingerprint android)"
has "plan sees main's fingerprint" "$out" "same fingerprint"

fp=$(cd "$WT" && "$S" fingerprint android)
echo "export default 2" >"$WT/src/App.js"
eq "JS change keeps the native fingerprint" "$(cd "$WT" && "$S" fingerprint android)" "$fp"
echo "// changed" >>"$WT/android/app/build.gradle"
ne "android change alters the android fingerprint" "$(cd "$WT" && "$S" fingerprint android)" "$fp"
ios_fp=$(cd "$RN" && "$S" fingerprint ios)
eq "android change keeps the ios fingerprint" "$(cd "$WT" && "$S" fingerprint ios)" "$ios_fp"
git -C "$WT" checkout -q -- .
mkdir -p "$WT/ios/Rn.xcworkspace/xcshareddata/swiftpm" "$WT/ios/Rn.xcodeproj/xcuserdata"
echo '{}' >"$WT/ios/Rn.xcworkspace/xcshareddata/swiftpm/Package.resolved"
echo x >"$WT/ios/Rn.xcodeproj/xcuserdata/me.plist"
eq "untracked Xcode state files keep the ios fingerprint" "$(cd "$WT" && "$S" fingerprint ios)" "$ios_fp"
echo "// new" >"$WT/ios/Extra.swift"
ne "an untracked source file alters the ios fingerprint" "$(cd "$WT" && "$S" fingerprint ios)" "$ios_fp"
rm -rf "$WT/ios/Extra.swift" "$WT/ios/Rn.xcworkspace" "$WT/ios/Rn.xcodeproj/xcuserdata"

touch "$RN/yarn.lock" && commit "$RN" yarn
out=$(cd "$RN" && "$S" plan ios)
has "yarn passes flags directly" "$out" "yarn run ios --no-packager"
hasnt "ios gets no ABI flag" "$out" "active-arch-only"
out=$(cd "$RN" && PAR_ANDROID_ABI=all "$S" plan android)
hasnt "PAR_ANDROID_ABI=all builds every ABI" "$out" "active-arch-only"

sed -i '' 's/react-native run-android/expo run:android/' "$RN/package.json"
out=$(cd "$RN" && "$S" plan android)
has "expo scripts use --no-bundler" "$out" "yarn run android --no-bundler"

echo "Expo"
EX=$(new_repo expo)
cat >"$EX/package.json" <<'EOF2'
{ "name": "ex", "scripts": { "android": "expo start --android", "ios": "expo start --ios" },
  "dependencies": { "expo": "54.0.0", "react-native": "0.81.0" } }
EOF2
mkdir -p "$EX/src" && echo "export default 1" >"$EX/src/App.js"
printf 'android/\nios/\n' >"$EX/.gitignore"
commit "$EX"
out=$(cd "$EX" && "$S" plan android)
has "expo start scripts become expo run" "$out" "npx expo run:android --no-bundler"
has "Expo without prebuild keeps android/ as the native folder" "$out" "platform:     android (android)"
fp=$(cd "$EX" && "$S" fingerprint android)
echo "export default 2" >"$EX/src/App.js"
eq "Expo JS change keeps the fingerprint before prebuild" "$(cd "$EX" && "$S" fingerprint android)" "$fp"

echo "ABI-aware cache"
fp=$(cd "$RN" && "$S" fingerprint android)
C=$HOME/Library/Caches/parallel-app-run/rn
fake_apk "$C/android-$fp-arm64-v8a/app-debug.apk" arm64-v8a
out=$(cd "$RN" && "$S" plan android arm64-v8a)
has "hit for the cached ABI" "$out" "cache:        HIT"
out=$(cd "$RN" && "$S" plan android x86_64)
has "miss for another ABI" "$out" "cache:        miss"
fake_apk "$C/android-$fp-any/app-debug.apk"
out=$(cd "$RN" && "$S" plan android x86_64)
has "APK without native libs fits any ABI" "$out" "android-$fp-any"

echo "Native Android warm, run log, RNWT_* alias"
NA=$(new_repo native)
mkdir -p "$NA/app/src" "$NA/ios/Na.xcodeproj"
echo "include ':app'" >"$NA/settings.gradle"
echo "class A" >"$NA/app/src/A.kt"
echo "x" >"$NA/ios/Na.xcodeproj/project.pbxproj"
echo "# readme" >"$NA/README.md"
echo "build/" >"$NA/.gitignore"
commit "$NA"
out=$(cd "$NA" && "$S" plan android)
has "detects native" "$out" "project:      native"
has "native android uses gradle" "$out" "./gradlew :app:assembleDebug"
fp=$(cd "$NA" && "$S" fingerprint android)
echo "more" >>"$NA/README.md"
eq "README change keeps the fingerprint" "$(cd "$NA" && "$S" fingerprint android)" "$fp"
echo "y" >>"$NA/ios/Na.xcodeproj/project.pbxproj"
eq "ios change keeps the android fingerprint" "$(cd "$NA" && "$S" fingerprint android)" "$fp"
echo "class B" >"$NA/app/src/B.kt"
ne "new source file alters the fingerprint" "$(cd "$NA" && "$S" fingerprint android)" "$fp"
commit "$NA" more

export RNWT_ANDROID_CMD="mkdir -p app/build/outputs/apk/debug && cp '$T/fake.apk' app/build/outputs/apk/debug/app-debug.apk"
fake_apk "$T/fake.apk" x86_64
(cd "$NA" && "$S" warm android) >/dev/null 2>"$T/warm.log"
eq "warm exits 0" "$?" 0
fp=$(cd "$NA" && "$S" fingerprint android)
if [ -f "$HOME/Library/Caches/parallel-app-run/native/android-$fp-x86_64/app-debug.apk" ]; then ok "warm caches the APK under its ABI"; else bad "warm caches the APK under its ABI" "$(cat "$T/warm.log")"; fi
out=$(cd "$NA" && "$S" stats)
has "stats lists android runs" "$out" "android"
has "stats counts cached builds" "$out" "Cached builds: 1"
unset RNWT_ANDROID_CMD
out=$(cd "$NA" && "$S" doctor 2>&1)
eq "doctor exits 0" "$?" 0
has "doctor reaches the configuration cache check" "$out" "configuration cache"
has "doctor reaches the cache summary" "$out" "build cache:"

fp=$(cd "$NA" && "$S" fingerprint android)
echo "a" >"$NA/app/src/파일 이름.kt"
ne "untracked non-ASCII file alters the fingerprint" "$(cd "$NA" && "$S" fingerprint android)" "$fp"
fp=$(cd "$NA" && "$S" fingerprint android)
echo "b" >"$NA/app/src/파일 이름.kt"
ne "editing it alters the fingerprint again" "$(cd "$NA" && "$S" fingerprint android)" "$fp"
rm "$NA/app/src/파일 이름.kt"

NI=$(new_repo noxcode)
echo "include ':app'" >"$NI/settings.gradle" && commit "$NI"
out=$(cd "$NI" && "$S" plan ios 2>&1)
st=$?
ne "plan fails without an Xcode project" "$st" 0
hasnt "no broken xcodebuild command is printed" "$out" "build:        xcodebuild"

echo "Flutter"
FL=$(new_repo flutter)
printf 'name: f\ndependencies:\n  flutter:\n    sdk: flutter\n' >"$FL/pubspec.yaml"
mkdir -p "$FL/lib" "$FL/test" "$FL/android" "$FL/ios"
echo "void main(){}" >"$FL/lib/main.dart"
echo "t" >"$FL/test/a_test.dart"
echo "include ':app'" >"$FL/android/settings.gradle"
commit "$FL"
out=$(cd "$FL" && "$S" plan android arm64-v8a)
has "detects flutter" "$out" "project:      flutter"
has "flutter builds only the device ABI" "$out" "flutter build apk --debug --target-platform android-arm64"
has "flutter ios builds for the simulator" "$(cd "$FL" && "$S" plan ios)" "flutter build ios --simulator --debug"
fp=$(cd "$FL" && "$S" fingerprint android)
echo "u" >>"$FL/test/a_test.dart"
eq "test change keeps the fingerprint" "$(cd "$FL" && "$S" fingerprint android)" "$fp"
echo "void x(){}" >>"$FL/lib/main.dart"
ne "Dart change alters the fingerprint" "$(cd "$FL" && "$S" fingerprint android)" "$fp"

export RNWT_IOS_CMD="mkdir -p build/ios/iphonesimulator/My.app && printf '<plist><dict/></plist>' >build/ios/iphonesimulator/My.app/Info.plist"
printf 'build/\n' >"$FL/.gitignore" && commit "$FL" ignore
(cd "$FL" && "$S" warm ios) >/dev/null 2>"$T/warm-ios.log"
fp=$(cd "$FL" && "$S" fingerprint ios)
if [ -d "$HOME/Library/Caches/parallel-app-run/flutter/ios-$fp/My.app" ]; then ok "Flutter iOS finds an app not named Runner"; else bad "Flutter iOS finds an app not named Runner" "$(cat "$T/warm-ios.log")"; fi
unset RNWT_IOS_CMD

echo "Migration from rn-worktree-run"
MG=$(new_repo migrate)
echo '{"dependencies":{"react-native":"0.80.0"}}' >"$MG/package.json"
commit "$MG"
mkdir -p "$HOME/Library/Caches/rn-worktree-run/migrate/ios-old"
(cd "$MG" && "$S" stats) >/dev/null
if [ -d "$HOME/Library/Caches/parallel-app-run/migrate/ios-old" ]; then ok "old cache folder moves to the new name"; else bad "old cache folder moves to the new name"; fi
LG=$(new_repo legacy)
mkdir -p "$LG/ios" "$LG/android" && echo '{"name":"root"}' >"$LG/package.json" && commit "$LG"
has "RNWT_* settings keep a repo on React Native" "$(cd "$LG" && RNWT_EXTRA_PATHS=packages "$S" plan android)" "project:      react-native"
out=$(cd "$MG" && PAR_PROJECT=bogus "$S" stats 2>&1)
has "rejects an unknown PAR_PROJECT" "$out" "PAR_PROJECT must be"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
