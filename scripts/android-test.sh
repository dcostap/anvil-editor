#!/usr/bin/env bash
# Builds the Companion and runs its instrumented tests on an emulator, never on a phone.
#
#   scripts/android-test.sh -e class io.github.dcostap.anvil.TranscriptTest
#   scripts/android-test.sh -e class 'io.github.dcostap.anvil.MachinesTest#hidesSpeechOnMachinesWithoutIt'
#   scripts/android-test.sh --keep          # build and install only, and keep the emulator for tests/lua/companion
#
# Arguments other than --keep go to `am instrument`. Without them, all instrumented tests run. The script uses a
# running emulator. Without one, it starts the AVD `anvil-test` and stops it at the end, unless --keep. It creates
# that AVD from the newest installed x86_64 system image (API 29 or later) when the AVD is missing.
set -euo pipefail

keep=0
args=()
for arg in "$@"; do
  if [ "$arg" = --keep ]; then keep=1; else args+=("$arg"); fi
done

root=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "${ANDROID_HOME:-}" ]; then
  if [ -n "${LOCALAPPDATA:-}" ]; then ANDROID_HOME="$LOCALAPPDATA/Android/Sdk"; else ANDROID_HOME="$HOME/Android/Sdk"; fi
fi
if command -v cygpath >/dev/null 2>&1; then ANDROID_HOME=$(cygpath -u "$ANDROID_HOME"); fi
export ANDROID_HOME
adb="$ANDROID_HOME/platform-tools/adb"
emulator="$ANDROID_HOME/emulator/emulator"
[ -e "$adb" ] || [ -e "$adb.exe" ] || { echo "No adb in $ANDROID_HOME. Set ANDROID_HOME to the Android SDK." >&2; exit 1; }

native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }

avd=anvil-test
avd_home="${ANDROID_AVD_HOME:-$HOME/.android/avd}"

create_avd() {
  local best="" best_api=0 dir api
  for dir in "$ANDROID_HOME"/system-images/android-*/*/x86_64; do
    [ -d "$dir" ] || continue
    api=${dir#"$ANDROID_HOME"/system-images/android-}; api=${api%%/*}
    case $api in *[!0-9]*) continue ;; esac
    # Prefer an image without the Play Store at the same API level.
    if [ "$api" -gt "$best_api" ] || { [ "$api" -eq "$best_api" ] && [[ $dir != *playstore* ]]; }; then
      best=$dir; best_api=$api
    fi
  done
  if [ "$best_api" -lt 29 ]; then
    echo "No x86_64 system image with API 29 or later. Install one with the SDK Manager, for example" >&2
    echo "  sdkmanager 'system-images;android-36;google_apis;x86_64'" >&2
    exit 1
  fi
  local image=${best#"$ANDROID_HOME"/} tag
  tag=$(basename "$(dirname "$best")")
  mkdir -p "$avd_home/$avd.avd"
  cat >"$avd_home/$avd.avd/config.ini" <<EOF
AvdId=$avd
avd.ini.displayname=$avd
avd.ini.encoding=UTF-8
abi.type=x86_64
disk.dataPartition.size=8G
hw.audioInput=yes
hw.cpu.arch=x86_64
hw.cpu.ncore=4
hw.gpu.enabled=yes
hw.gpu.mode=swiftshader_indirect
hw.keyboard=yes
hw.lcd.density=420
hw.lcd.height=2400
hw.lcd.width=1080
hw.mainKeys=no
hw.ramSize=4096
image.sysdir.1=$image/
tag.id=$tag
target=android-$best_api
EOF
  printf 'avd.ini.encoding=UTF-8\npath=%s\ntarget=android-%s\n' "$(native "$avd_home/$avd.avd")" "$best_api" >"$avd_home/$avd.ini"
  echo "Created the AVD $avd from $image" >&2
}

running() { "$adb" devices | sed -n 's/^\(emulator-[0-9]*\)[[:space:]]*device$/\1/p' | head -n 1; }

serial=${ANDROID_SERIAL:-$(running)}
started=""
if [ -z "$serial" ]; then
  [ -f "$avd_home/$avd.ini" ] || create_avd
  log=$(mktemp)
  "$emulator" -avd "$avd" -no-window -no-snapshot -no-boot-anim -no-metrics >"$log" 2>&1 &
  started=$!
  echo "Starting the emulator $avd" >&2
  for _ in $(seq 1 180); do
    serial=$(running)
    [ -n "$serial" ] && break
    kill -0 "$started" 2>/dev/null || { cat "$log" >&2; exit 1; }
    sleep 2
  done
  [ -n "$serial" ] || { echo "The emulator did not start" >&2; exit 1; }
fi
case $serial in emulator-*) ;; *) echo "$serial is not an emulator. Tests never run on a phone." >&2; exit 1 ;; esac
export ANDROID_SERIAL=$serial

stop() { if [ -n "$started" ] && [ "$keep" = 0 ]; then "$adb" emu kill >/dev/null 2>&1 || true; fi; }
trap stop EXIT

for _ in $(seq 1 180); do
  [ "$("$adb" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break
  sleep 2
done

(cd "$root/android" && ./gradlew assembleDebug assembleDebugAndroidTest --console=plain -q)
apks="$root/android/app/build/outputs/apk"
"$adb" install -r -t "$apks/debug/app-debug.apk" >/dev/null
"$adb" install -r -t "$apks/androidTest/debug/app-debug-androidTest.apk" >/dev/null
echo "Installed the Companion and its tests on $serial" >&2

if [ "$keep" = 1 ] && [ ${#args[@]} -eq 0 ]; then exit 0; fi
output=$(MSYS_NO_PATHCONV=1 "$adb" shell am instrument -w "${args[@]}" io.github.dcostap.anvil.test/androidx.test.runner.AndroidJUnitRunner | tr -d '\r')
printf '%s\n' "$output"
grep -q '^OK (' <<<"$output"
