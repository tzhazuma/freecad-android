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
rm -f "$HOME"/.gradle/init.d/maven-mirror.gradle 2>/dev/null || true
chmod +x gradlew
set +e
./gradlew --no-daemon --stacktrace :app:assembleDebug > "$WORK/log-gradle.txt" 2>&1
rc=$?
set -e
if [ $rc -ne 0 ]; then
  echo "GRADLE FAILED rc=$rc"; tail -120 "$WORK/log-gradle.txt"; exit $rc
fi
APK="$APP/app/build/outputs/apk/debug/app-debug.apk"
[ -f "$APK" ] || { echo "APK not found at $APK"; exit 1; }
APK_NAME="FreeCAD-${FREECAD_REF}-android-arm64.apk"
cp "$APK" "$OUT/$APK_NAME"
BT="$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)"
NDK_BIN="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}/toolchains/llvm/prebuilt/linux-x86_64/bin"

echo "== aapt2 dump badging =="
"$BT/aapt2" dump badging "$OUT/$APK_NAME" > "$OUT/badging.txt" 2>&1 || true
grep -E "^package:|sdkVersion|targetSdkVersion|native-code|application-label" "$OUT/badging.txt" || true
grep -q "^package: name='org.freecad.android'" "$OUT/badging.txt" || { echo "ERROR: package name mismatch"; exit 1; }
grep -q "versionName='${FREECAD_REF}'" "$OUT/badging.txt" || { echo "ERROR: versionName is not ${FREECAD_REF}"; exit 1; }
grep -q "native-code: 'arm64-v8a'" "$OUT/badging.txt" || { echo "ERROR: native-code arm64-v8a missing"; exit 1; }
SDKVER="$(grep -oE "^(sdkVersion|minSdkVersion):'[0-9]+'" "$OUT/badging.txt" | grep -oE "[0-9]+" | head -1 || true)"
echo "minSdk=$SDKVER"
[ -n "$SDKVER" ] && [ "$SDKVER" -ge 30 ] || { echo "ERROR: minSdk $SDKVER < 30 (libpython3.11 built for API 31 needs bionic API 30+ symbols)"; exit 1; }

unzip -l "$OUT/$APK_NAME" > "$OUT/apk-contents.txt"
echo "== required files inside APK =="
MISSING=0
for f in lib/arm64-v8a/libFreeCADGui.so lib/arm64-v8a/libFreeCADBase.so lib/arm64-v8a/libFreeCADApp.so \
         lib/arm64-v8a/libFreeCAD_arm64-v8a.so lib/arm64-v8a/libpython3.11.so lib/arm64-v8a/libCoin.so \
         lib/arm64-v8a/libTKernel.so lib/arm64-v8a/libQt6Core_arm64-v8a.so lib/arm64-v8a/libGL.so \
         lib/arm64-v8a/libGLU.so \
         lib/arm64-v8a/libplugins_platforms_qtforandroid_arm64-v8a.so \
         lib/arm64-v8a/Part.so lib/arm64-v8a/PartGui.so \
         assets/pylib/lib/python3.11/site-packages/PySide6/__init__.py \
         assets/pylib/lib/python3.11/site-packages/shiboken6/__init__.py \
         assets/pylib/lib/python3.11/os.py assets/pylib/lib/python3.11/site-packages/freecad/__init__.py \
         assets/modmap.txt assets/scripts/selftest.py; do
  if grep -q " $f$" "$OUT/apk-contents.txt"; then echo "  OK      $f"; else echo "  MISSING $f"; MISSING=$((MISSING+1)); fi
done
if [ "$MISSING" -ne 0 ]; then echo "ERROR: $MISSING required files missing from APK"; exit 1; fi

echo "== extract all packaged native libs =="
TMPD="$WORK/out/elfcheck"; rm -rf "$TMPD"; mkdir -p "$TMPD"
unzip -q -o "$OUT/$APK_NAME" 'lib/arm64-v8a/*.so' -d "$TMPD"
echo "packaged .so count: $(ls "$TMPD"/lib/arm64-v8a/*.so | wc -l)"

echo "== bionic ELF check (no glibc) =="
for so in "$TMPD"/lib/arm64-v8a/libFreeCADGui.so "$TMPD"/lib/arm64-v8a/libFreeCADBase.so \
          "$TMPD"/lib/arm64-v8a/libFreeCAD_arm64-v8a.so "$TMPD"/lib/arm64-v8a/libpython3.11.so; do
  [ -f "$so" ] || continue
  echo "-- $(basename "$so")"
  "$NDK_BIN/llvm-readelf" -d "$so" 2>/dev/null | grep NEEDED | sed 's/^/   /' || true
done
if "$NDK_BIN/llvm-readelf" -d "$TMPD"/lib/arm64-v8a/*.so 2>/dev/null | grep -q "libc\.so\.6"; then
  echo "ERROR: glibc dependency detected"; exit 1
fi
echo "no glibc NEEDED entries"

echo "== 16 KB page alignment check (ELF LOAD align) =="
python3 - "$TMPD/lib/arm64-v8a" "$NDK_BIN/llvm-readelf" <<'PY'
import glob, os, re, subprocess, sys
d, readelf = sys.argv[1], sys.argv[2]
own_prefixes = ("libFreeCAD", "libCoin", "libTK", "libGL", "libGLU", "libpython", "libfreetype", "libOndselSolver")
bad_own, bad_other = [], []
for so in sorted(glob.glob(os.path.join(d, "*.so"))):
    out = subprocess.run([readelf, "-l", so], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace").stdout
    aligns = []
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0] == "LOAD":
            m = re.search(r"0x([0-9a-fA-F]+)$", line.strip())
            if m:
                aligns.append(int(m.group(1), 16))
    if not aligns:
        continue
    mn = min(aligns)
    if mn < 0x4000:
        name = os.path.basename(so)
        (bad_own if name.startswith(own_prefixes) else bad_other).append((name, mn))
print("own libs aligned <16KB:", bad_own if bad_own else "none")
print("other libs aligned <16KB:", [n for n, _ in bad_other] if bad_other else "none")
if bad_own:
    print("ERROR: own native libs not 16KB-aligned:", bad_own)
    sys.exit(1)
PY

echo "== zipalign ensure + -c -P 16 4 =="
if ! "$BT/zipalign" -c -P 16 4 "$OUT/$APK_NAME" >/dev/null 2>&1; then
  echo "Running zipalign -P 16 and re-signing with debug key before check..."
  "$BT/zipalign" -f -P 16 4 "$OUT/$APK_NAME" "$OUT/aligned.apk"
  mv "$OUT/aligned.apk" "$OUT/$APK_NAME"
  KS="$HOME/.android/debug.keystore"
  if [ ! -f "$KS" ]; then
    keytool -genkeypair -v -keystore "$KS" -storepass android -alias AndroidDebugKey -keypass android -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
  fi
  "$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android --out "$OUT/signed.apk" "$OUT/$APK_NAME"
  mv "$OUT/signed.apk" "$OUT/$APK_NAME"
fi
if "$BT/zipalign" -c -P 16 4 "$OUT/$APK_NAME"; then
  echo "ZIPALIGN_16K_OK"
else
  echo "ERROR: zipalign 16KB check failed"; exit 1
fi

echo "== apksigner verify =="
if [ -x "$BT/apksigner" ] || [ -f "$BT/apksigner" ]; then
  "$BT/apksigner" verify --verbose "$OUT/$APK_NAME" | head -12 || { echo "ERROR: apksigner verify failed"; exit 1; }
  "$BT/apksigner" verify --print-certs "$OUT/$APK_NAME" | head -6 || true
else
  echo "apksigner not found in $BT"
fi

(cd "$OUT" && sha256sum "$APK_NAME" > SHA256SUMS.txt && cat SHA256SUMS.txt)
ls -l "$OUT/$APK_NAME"
echo "APK_STAGE_OK"
