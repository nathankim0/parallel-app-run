<p align="center">
  <img src="assets/banner.jpg" alt="parallel-app-run banner" width="100%">
</p>

<p align="center">
  <a href="README.md">English</a> · <b>한국어</b>
</p>

# parallel-app-run

**여러 git worktree에서 모바일 앱을 동시에 띄웁니다. worktree마다 시뮬레이터가 따로 붙고, 몇 분 걸리던 실행이 몇 초로 줄어듭니다.**

## 무엇인가

[Claude Code](https://claude.com/claude-code)와 [Codex](https://github.com/openai/codex)용 에이전트 스킬이고, 실제 동작은 Bash 스크립트 하나가 합니다. macOS에서 React Native(Expo 포함), Flutter, 네이티브 Android, 네이티브 iOS 앱을 빌드하고 실행합니다. 에이전트 여러 개가, 또는 사람과 에이전트가 worktree를 나눠 병렬로 일하는 상황을 위해 만들었습니다.

## 왜 만들었나

worktree를 새로 만들면 `yarn install`, `pod install`, 새 빌드 폴더에서의 네이티브 전체 컴파일을 처음부터 다시 합니다. 켜져 있는 시뮬레이터 하나를 두고 서로 다투기도 합니다. 에이전트 여러 개를 병렬로 돌리면 worktree마다 몇 분씩 걸리고, 앱이 서로의 위에 덮어 설치됩니다. 대부분은 다른 worktree가 이미 한 일을 반복하는 것입니다. 이 스킬은 각 작업을 한 번만 하고 나머지는 재사용합니다.

## 하는 일

| 단계 | 기존 | parallel-app-run |
| --- | --- | --- |
| 의존성 (`node_modules`, `.yarn/cache`, `ios/Pods`) | 다시 받고 다시 링크 | 메인 worktree에서 APFS copy-on-write로 복제한 뒤 거의 할 일 없는 install |
| 바이너리 입력이 그대로일 때 네이티브 빌드 | Xcode / Gradle 전체 빌드 | **건너뜀**: fingerprint가 같은 캐시된 `.app` / `.apk`를 설치하고 실행 |
| 입력이 바뀌었을 때 | 전부 컴파일 | worktree끼리 공유하는 ccache, Gradle 빌드 캐시, 기기 ABI 하나만 빌드 |
| 기기 | 모든 worktree가 켜진 시뮬레이터 하나를 씀 | [simlock](https://github.com/callstackincubator/simlock)이 있으면 worktree마다 가벼운 시뮬레이터·에뮬레이터 하나씩 |
| "왜 느리지?" | 추측 | `doctor`가 설정을 점검하고 `stats`가 적중률과 시간을 보여 줌 |

fingerprint가 보는 범위는 프로젝트 종류에 따라 다릅니다.

| 프로젝트 | 감지 기준 | 캐시된 빌드를 재사용하는 조건 |
| --- | --- | --- |
| React Native, Expo | `package.json`에 `react-native` 또는 `expo` | 네이티브 입력이 같을 때 (`ios/` 또는 `android/`, 패키지 파일, lockfile, patches, 앱 설정, `.env`). JS는 Metro에서 받으므로 JS만 바꾼 경우는 항상 적중합니다. |
| Flutter | `pubspec.yaml`에 `sdk: flutter` | 앱 코드 전체가 같을 때 (테스트와 문서는 제외) |
| 네이티브 Android / iOS | 그 밖에 Gradle 또는 Xcode 프로젝트가 있는 경우 | 해당 플랫폼 코드 전체가 같을 때 (문서는 제외) |

Flutter와 네이티브 앱은 같은 코드에서 출발한 worktree끼리 적중합니다. 한 커밋에서 에이전트 여러 개를 시작할 때, 리뷰·QA용 worktree, 이미 빌드했던 브랜치로 돌아갈 때가 그렇습니다.

## 예시

React Native 앱(Gradle 태스크 약 1,200개)을 같은 worktree에서 두 번 실행한 실제 출력입니다. 일부를 줄였습니다.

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

41초짜리 miss도 Gradle 캐시가 이미 데워진 상태였습니다. 같은 앱을 캐시 없이 빌드하면 몇 분이 걸립니다. 네이티브 입력이 같은 다른 worktree는 JS를 얼마나 바꿨든 적중 경로를 탑니다.

## 요구 사항

- APFS 볼륨의 macOS (`cp -c`용)
- iOS는 Xcode, Android는 Android SDK
- React Native는 Node, Flutter는 `PATH`에 있는 Flutter
- 권장: `brew install ccache`, worktree마다 기기를 따로 쓰려면 [simlock](https://github.com/callstackincubator/simlock), 기기를 가볍게 하려면 [simslim](https://github.com/MobAI-App/simslim)과 [avdslim](https://github.com/kdbhalala/avdslim)

## 설치

### Claude Code 플러그인으로

```
/plugin marketplace add nathankim0/parallel-app-run
/plugin install parallel-app-run@parallel-app-run
```

### Claude Code와 Codex 개인 스킬로 (심볼릭 링크, `git pull`로 업데이트)

```bash
git clone https://github.com/nathankim0/parallel-app-run ~/parallel-app-run
~/parallel-app-run/install.sh          # or: install.sh claude | install.sh codex
brew install ccache                    # recommended
```

`~/.claude/skills`와 `${CODEX_HOME:-~/.codex}/skills`에 스킬을 링크하고, 예전 이름 `rn-worktree-run`으로 남은 링크는 지웁니다. 에이전트를 다시 시작한 뒤 아무 worktree에서 "iOS로 앱 실행해"(또는 Android)라고 하면 됩니다. Codex에서는 `$parallel-app-run`으로 직접 부를 수도 있습니다.

### Codex 스킬 설치기

Codex 안에서 "`nathankim0/parallel-app-run`의 `skills/parallel-app-run` 경로에서 스킬 설치해"라고 하면 됩니다. 복사 방식이라 `git pull`로는 업데이트되지 않습니다.

### rn-worktree-run에서 넘어올 때

새로 받은 저장소에서 `install.sh`를 다시 실행하세요. `RNWT_*` 환경변수는 그대로 동작하고, 캐시 폴더는 처음 쓸 때 새 이름으로 옮겨지며, simlock lease도 이어집니다. fingerprint에 프로젝트 종류가 들어가도록 바뀌어서, 업그레이드 후 첫 실행은 한 번 빌드합니다.

## 사용법

에이전트에게 앱을 실행해 달라고 하면 됩니다. 스크립트를 직접 쓸 때는 이렇게 합니다.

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

프로젝트마다 다른 값은 스킬이 아니라 본인의 에이전트 지침에 적어 두세요.

```markdown
- In ~/my-app (and its worktrees), run the app with the parallel-app-run skill using
  PAR_POST_SETUP="yarn codegen" and PAR_EXTRA_PATHS="packages".
```

### 설정

| 변수 | 기본값 |
| --- | --- |
| `PAR_PROJECT` | 자동 감지: `react-native`, `flutter`, `native` |
| `PAR_ANDROID_DIR` / `PAR_IOS_DIR` | `android/`, `ios/`가 있으면 그 폴더, 없으면 저장소 루트 |
| `PAR_ANDROID_MODULE` | `app` (네이티브 Android) |
| `PAR_IOS_SCHEME` | `xcodebuild -list`의 첫 scheme (네이티브 iOS) |
| `PAR_ANDROID_ABI` | `auto`는 기기 ABI만 빌드, `all`은 모든 ABI 빌드 |
| `PAR_IOS_CMD` / `PAR_ANDROID_CMD` | 프로젝트 종류별 기본 명령. 직접 지정한 명령은 fingerprint에 포함됨 |
| `PAR_POST_SETUP` | 없음. install 뒤에 실행할 명령 (codegen, 컴파일 단계) |
| `PAR_COPY_FILES` | `.env .env.local local.properties ios/.xcode.env.local android/local.properties` |
| `PAR_EXTRA_PATHS` | 없음. React Native에서 네이티브 빌드에 영향을 주는 경로 (예: `packages`) |
| `PAR_METRO_PORT` | `8081` |
| `PAR_CACHE_DIR` / `PAR_CACHE_KEEP` | `~/Library/Caches/parallel-app-run/<repo>` / 플랫폼별 `6`개 |
| `PAR_DEVICES` | `auto` (simlock이 있으면 사용), `simlock`, `local` |
| `PAR_IOS_MODEL` / `PAR_ANDROID_MODEL` | simlock 기본 iPhone / 폰 |
| `PAR_LEASE_TTL` | `4h`, 실행할 때마다 연장 |
| `PAR_SLIM` | `1`, `0`이면 simslim / avdslim을 쓰지 않음 |
| `PAR_AVDSLIM_ARGS` | `--skip=location` |
| `PAR_LEASE_ARGS` | 없음. `simlock lease`에 넘길 인자 (예: `--mode full`) |

### simlock으로 기기 가볍게 쓰기

메모리를 아끼는 simlock 권장 설정입니다.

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

lease는 4시간이고 `run`할 때마다 연장됩니다. simlock이 없거나 `PAR_DEVICES=local`이면 켜져 있는 시뮬레이터나 첫 번째 AVD를 쓰고, 스크립트가 직접 켠 기기는 가볍게 만듭니다.

## 한계

- 시뮬레이터·에뮬레이터용 디버그 빌드만 다룹니다. 릴리스 빌드와 실기기는 지원하지 않습니다.
- fingerprint 밖의 입력(ignore된 파일, Xcode / NDK / Flutter 업그레이드)이 바뀌면 `build`로 다시 빌드해야 합니다.
- React Native의 `ios` / `android` 스크립트는 디버그 variant를 빌드해야 합니다 (CLI 기본값).
- `warm`은 React Native를 지원하지 않습니다. React Native CLI는 빌드하면서 설치까지 하기 때문입니다.
- 실제 앱으로 끝까지 검증한 것은 React Native(Android, iOS)입니다. 첫 실행은 빌드하고, 다음 실행은 0~1초 만에 적중했습니다. Flutter와 네이티브 프로젝트 지원은 `tests/smoke.sh`의 기기 없는 테스트로 확인했습니다. 실제 프로젝트에서 써 본 결과를 알려 주시면 반영하겠습니다.

## 저장소 구조

```text
skills/parallel-app-run/SKILL.md                    # instructions the agent follows
skills/parallel-app-run/scripts/parallel-app-run.sh # the script
skills/parallel-app-run/agents/openai.yaml          # Codex metadata
tests/smoke.sh                                       # device-free tests
install.sh                                           # symlink installer
.claude-plugin/                                      # plugin and marketplace metadata
```

## 크레딧

기기 공유는 [simlock](https://github.com/callstackincubator/simlock), 기기 경량화는 [simslim](https://github.com/MobAI-App/simslim)과 [avdslim](https://github.com/kdbhalala/avdslim), 컴파일 결과 공유는 [ccache](https://ccache.dev)를 씁니다.

## 라이선스

MIT
