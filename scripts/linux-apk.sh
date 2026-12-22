#!/usr/bin/env bash
# Build the APK with Gradle and verify its contents.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$REPO_ROOT/android-app"
WORK="${WORK:-${GITHUB_WORKSPACE:-$PWD}/work}"
FREECAD_REF="${FREECAD_REF:-26.3}"
OUT="$WORK/out"; mkdir -p "$OUT"
export ANDROID_HOME="${ANDROID_HOME:-/usr/local/lib/android/sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export QT_ANDROID_DIR="${QT_ANDROID_DIR:-$WORK/Qt/6.8.3/android_arm64_v8a}"
export PATH="$ANDROID_HOME/platform-tools:$PATH"

cd "$APP"
chmod +x gradlew
set +e
./gradlew --no-daemon --stacktrace :app:assembleDebug > "$WORK/log-gradle.txt" 2>&1
rc=$?
set -e
if [ $rc -ne 0 ]; then
  echo "GRADLE FAILED rc=$rc"; tail -100 "$WORK/log-gradle.txt"; exit $rc
fi
APK="$APP/app/build/outputs/apk/debug/app-debug.apk"
[ -f "$APK" ] || { echo "APK not found at $APK"; exit 1; }
APK_NAME="FreeCAD-${FREECAD_REF}-android-arm64.apk"
cp "$APK" "$OUT/$APK_NAME"
BT="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)"
"$BT/aapt2" dump badging "$OUT/$APK_NAME" > "$OUT/badging.txt" 2>&1 || true
grep -E "^package:|sdkVersion|targetSdkVersion|native-code" "$OUT/badging.txt" || true
unzip -l "$OUT/$APK_NAME" > "$OUT/apk-contents.txt"
echo "== required libs inside APK =="
for f in lib/arm64-v8a/libFreeCADGui.so lib/arm64-v8a/libFreeCADBase.so lib/arm64-v8a/libFreeCADApp.so \
         lib/arm64-v8a/libFreeCAD_arm64-v8a.so lib/arm64-v8a/libpython3.11.so lib/arm64-v8a/libCoin.so \
         lib/arm64-v8a/libTKernel.so lib/arm64-v8a/libQt6Core_arm64-v8a.so lib/arm64-v8a/libGL.so \
         assets/pylib/lib/python3.11/site-packages/PySide6/__init__.py assets/modmap.txt; do
  if grep -q " $f$" "$OUT/apk-contents.txt"; then echo "  OK      $f"; else echo "  MISSING $f"; fi
done
echo "== bionic ELF check (no glibc) =="
NDK_BIN="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}/toolchains/llvm/prebuilt/linux-x86_64/bin"
TMPD="$WORK/out/elfcheck"; rm -rf "$TMPD"; mkdir -p "$TMPD"
unzip -q -o "$OUT/$APK_NAME" 'lib/arm64-v8a/libFreeCADGui.so' 'lib/arm64-v8a/libFreeCADBase.so' \
  'lib/arm64-v8a/libFreeCAD_arm64-v8a.so' 'lib/arm64-v8a/libpython3.11.so' -d "$TMPD" || true
for so in "$TMPD"/lib/arm64-v8a/*.so; do
  [ -f "$so" ] || continue
  echo "-- $(basename "$so")"
  "$NDK_BIN/llvm-readelf" -d "$so" 2>/dev/null | grep NEEDED | sed 's/^/   /' || true
done
if "$NDK_BIN/llvm-readelf" -d "$TMPD"/lib/arm64-v8a/*.so 2>/dev/null | grep -q "libc\.so\.6"; then
  echo "ERROR: glibc dependency detected"; exit 1
fi
(cd "$OUT" && sha256sum "$APK_NAME" > SHA256SUMS.txt && cat SHA256SUMS.txt)
ls -l "$OUT/$APK_NAME"
echo "APK_STAGE_OK"
