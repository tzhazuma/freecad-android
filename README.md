# FreeCAD for Android (unofficial port)

An **unofficial, experimental Android port of [FreeCAD](https://github.com/FreeCAD/FreeCAD)**,
built from source for **arm64-v8a** devices running **Android 12 / API 31 or newer**.

This is a community effort and is **not affiliated with, endorsed by, or supported by the
FreeCAD project**. Bug reports belong here, not on the upstream tracker.

![FreeCAD GUI running on an Android arm64 device](screenshots/freecad-gui-final.png)

---

## Status

Honest snapshot of where the port stands today:

| Area | State |
| --- | --- |
| **GUI** | ✅ Launches to FreeCAD's **Start page** and renders on a real arm64 device (Coin3D + gl4es on top of GLES). |
| **Headless `FreeCADCmd`** | ✅ Fully working. 18 workbenches load and run in a terminal/ADB shell. |
| **Open / Save in the GUI** | ✅ Routed through Android's document picker (the vivo file manager on this ROM). Qt's Android `QFileDialog` helper returns a `content://` URI; the port resolves it back to the file path FreeCAD needs. A full on-device open/save round-trip is being verified. |
| **PySide / PySide6** | ✅ The 6.8.3 Android wheels are shipped in the APK; workbenches that use them load. |

The old "opening a document segfaults" limitation is gone: the GUI document path,
the EGL/GLES setup and the Start page have all been fixed. The remaining rough edge is
the shared-test-device ANR described in `STATUS.md` (input injected while the Qt main
thread is still starting), not the document loader.

## Requirements

- **CPU:** `arm64-v8a` **only** (no `armeabi-v7a`, no `x86_64` emulator support).
- **OS:** **Android 12 (API 31) or newer.**
- A device with a working OpenGL ES driver; a GPU that supports GLES 3.x is recommended.
- Enough free storage for the APK (~302 MB debug build) plus unpacked native libraries.

## Install (sideload)

1. Download the APK from the **Releases** page of this repository (release assets are *not*
   committed to git — see [Release plan](#release-plan)).
2. Enable **Install unknown apps** for your file manager or `adb`:
   ```bash
   adb install -r FreeCAD-android-arm64-v8a-<version>.apk
   ```
   or copy the APK to the device and open it from the file manager.
3. Launch **FreeCAD** from the app drawer.

The APK published from CI is currently **debug-signed**; see the release plan for how to
produce a release-signed build.

## Build from source

The build is a cross-compilation of Qt, Coin3D, OpenCASCADE and FreeCAD for Android. It is
long (hours) and disk-hungry (tens of GB).

### Toolchain

- **Qt 6.6.3 for Android** (`android_arm64_v8a`), installed with `aqtinstall`.
- **Android NDK 28.2.13676358** and a matching SDK / `build-tools`.
- **CMake** and **Ninja** from the Android SDK/NDK bundle.
- **gl4es** — the GL→GLES translation layer FreeCAD's Coin3D needs on Android.
- **Coin3D** built against gl4es and Qt 6.
- **OpenCASCADE (OCCT) 7.9.3**, plus Boost, FreeType, HarfBuzz, Xerces-C, yaml-cpp, GLU and
  a CPython 3.13 cross-build for the embedded interpreter.

### Steps

```bash
# 1. Dependencies — cross-compile for arm64-v8a into a common prefix
#    (gl4es, Coin3D, OCCT, Boost, FreeType, HarfBuzz, Xerces-C, yaml-cpp, GLU, CPython 3.13)
#    see scripts/ for the per-library invocations used to produce prefix/arm64-v8a/

# 2a. Coin3D (in a coin3d/coin checkout, before FreeCAD configure)
cd /path/to/coin
git apply /path/to/freecad-android/patches/coin-android/01-cmake-android-gles.patch
git apply /path/to/freecad-android/patches/coin-android/02-gl-headers-use-gl4es.patch
git apply /path/to/freecad-android/patches/coin-android/03-egl-bind-gles-on-android.patch

# 2b. gl4es (in a ptitSeb/gl4es checkout; header uses -p0 paths include/GL/glext.h)
cd /path/to/gl4es
git apply -p0 /path/to/freecad-android/patches/freecad-gui/gl4es-glext-gles-align.patch

# 2c. FreeCAD itself (individual 04 + 05 apply cleanly on 26.3 and main; do NOT glob *.patch,
#     which also pulls in the archived ALL-* combined bundle and gl4es header patch)
cd /path/to/FreeCAD
git apply /path/to/freecad-android/patches/freecad-gui/04-saf-file-dialog.patch
git apply /path/to/freecad-android/patches/freecad-gui/05-android-start-page.patch

cmake -S . -B build-android \
  -DCMAKE_TOOLCHAIN_FILE=$ANDROID_NDK/build/cmake/android.toolchain.cmake \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-31 \
  -DCMAKE_PREFIX_PATH=$PREFIX/arm64-v8a \
  -DCMAKE_BUILD_TYPE=Release
cmake --build build-android -j"$(nproc)"

# 3. Gradle — package the native libraries and the Python runtime
cd /path/to/freecad-android/android-app
./gradlew assembleDebug
```

The Gradle project picks up the cross-built `.so` files from `jniLibs/arm64-v8a/` and the
Python runtime from `runtime-bundle/`.

## Known limitations

- **PySide / PySide6 are shipped but not every upstream Python feature has been exercised.**
  The 6.8.3 Android wheels are bundled in the APK, so workbenches that import PySide at
  startup can load; features that assume a desktop Qt stack may still fail.
- **Disabled workbenches:** `Fem`, `CAM`, `BIM` and `OpenSCAD` are currently disabled in this
  port.
- **arm64-v8a only.** No 32-bit ARM, no x86/x86_64 emulator builds.
- **First launch is slow.** The APK carries ~220 MB of Python/workbench assets; they are
  unpacked once into the app's private directory (a version marker skips it afterwards).
- Python-side and GUI-side features that require Qt WebEngine, multimedia, or a full desktop
  windowing stack are not expected to work.

## Repository layout

| Path | Contents |
| --- | --- |
| `patches/` | `freecad-gui/` and `coin-android/` patches applied to FreeCAD and Coin3D. |
| `android-app/` | Gradle project (Java/Kotlin shell, `jniLibs/`, packaging). |
| `scripts/` | Build helper scripts used for the cross-compilation. |
| `screenshots/` | Screenshots from real-device runs (committed). |
| `gl-stubs/` | Stub `libGL.so` / `libGLU.so` for link-time use. |
| `ref/`, `probe/` | Reference material and probe harnesses. |

Build trees, the Qt installation, downloaded tarballs, the dependency prefix and generated
APKs are **not** committed — see `.gitignore`.

## Credits

This port stands on the work of others:

- **[FreeCAD](https://github.com/FreeCAD/FreeCAD)** — the application itself.
- **[Coin3D](https://github.com/coin3d/coin)** — the 3D scene graph FreeCAD's GUI is built on.
- **[gl4es](https://github.com/ptitSeb/gl4es)** — OpenGL 1.x/2.x → OpenGL ES translation.
- **[Qt](https://www.qt.io/)** — application framework (Qt 6.6.3).
- **[OpenCASCADE (OCCT)](https://dev.opencascade.org/)** — the CAD kernel.
- Boost, FreeType, HarfBuzz, Xerces-C, yaml-cpp, GLU, CPython and the Android NDK toolchain.

## Licensing

FreeCAD is distributed under the **GNU Lesser General Public License, version 2.1 or later
(LGPL-2.1-or-later)**, with some components under other compatible licences (see FreeCAD's
`LICENSE` file and per-file headers). This repository redistributes FreeCAD code and links
against LGPL components, so:

- The repository **must ship the licence texts** — at minimum `LGPL-2.1` and `GPL-2.0`
  (FreeCAD's licence file references both), plus the licence texts of the bundled
  third-party libraries (Qt — LGPL-3.0/GPL-3.0/commercial, OCCT — LGPL-2.1 with exception,
  Coin3D — BSD-3-Clause/GPL, gl4es — MIT).
- **LGPL components' source must be available.** For every LGPL-licensed library that is
  linked into the APK (FreeCAD, Qt, OCCT, and any other LGPL dependency), the repo must
  either ship the **corresponding source**, including the modifications made for this port
  (the `patches/` directory covers the FreeCAD and Coin3D changes), **or** provide a valid
  **written offer** to supply that source to anyone who receives the binary.
- Because the APK statically links or bundles these libraries, keeping the patches and a
  build recipe in-tree is the practical way to satisfy the source obligation.

Add a `LICENSE` file (or `LICENSES/` directory) with the full texts before publishing.

## Contributing

Issues and pull requests are welcome, especially around:

- the GUI document-loading segfault,
- a PySide/PySide6 replacement or stub layer for Android,
- re-enabling Fem / CAM / BIM / OpenSCAD,
- additional ABIs.

Please include device model, Android version, and a `logcat` capture with any bug report.

---

## Touch input: the stale window that eats taps

Symptom: taps feel unreliable, and logcat repeats

```
(qt.qpa.input.methods) Touch event received for non-existing window 6
```

### What that warning means

Qt routes touches by Android **view id**. Each top-level `QWindow` is backed by a Java
`org.qtproject.qt.android.QtWindow`; `QtWindow.onTouchEvent` hands its id to
`QtInputDelegate.sendTouchEvent`, and on the C++ side `androidjniinput.cpp` resolves it through
`QtAndroid::windowFromId()`, which scans `QGuiApplication::allWindows()` for a
`QAndroidPlatformWindow` whose `nativeViewId()` matches. When nothing matches, Qt prints that
warning and **drops the event**.

The view in question comes from Qt itself: `QtActivityDelegate.removeTopLevelWindow()` stashes
the last window's view in `m_dummyView` and deliberately leaves it in the `QtRootLayout` until
the next window is added. It is no longer in `m_topLevelWindows`, but it is still visible, so it
sits above the real window and swallows touches meant for it.

### Why FreeCAD and not the other ports

FreeCAD is the only one of these Qt ports that creates extra top-level windows while starting:
`StartupPostProcess::checkOpenGL()` builds and destroys a throwaway `QWindow`, and the splash
handover mounts and tears down a `QSplashScreen` before the main window is shown. Octave and the
minimal Qt probe have the same `MainActivity` shape and never print the warning.

FreeCAD's `MainActivity` was not the problem: it has no `dispatchTouchEvent`, no
`setContentView`, no added views, no surface callbacks.

### The fix

An audit runs on the UI thread at 6, 12, 20, 35 and 60 seconds after `super.onCreate`,
reflects Qt's delegate (`m_layout`, `m_topLevelWindows`, `m_dummyView`), walks the
`QtRootLayout`'s direct children and removes any `QtWindow` child that Qt no longer tracks —
but only while a tracked live child remains, so the legitimate splash-handover dummy is never
removed. Field lookups fail soft if a future Qt renames them.

Verified on device: the hierarchy holds one `QtRootLayout` and one `QtWindow`, `dumpsys input`
reports `responsive=true`, deliberate taps took `gfxinfo` from 97 to 99 frames and then to 151
on a full repaint, and `non-existing window` appears zero times afterwards.

Note that this ROM suppresses Java `Log.*` entirely, so the audit's own decisions never appear
in logcat — `dumpsys` and `gfxinfo` are the evidence.

### If the warning returns

The remaining FreeCAD-specific trigger is `checkOpenGL()`'s throwaway `QWindow`. Skipping it on
`Q_OS_ANDROID`, or replacing the `QWindow` with a `QOffscreenSurface` + `QOpenGLContext`, would
remove that window from the handover entirely.

## Upstream patch verification status (verified 2026-12-22)

Repo patches target **three separate upstream trees**, not FreeCAD alone (see step 2a–2c above):

- FreeCAD `26.3` (`bdfd04f9...`) and `main` (`27f8f8a5...`): `04-saf-file-dialog.patch` and refreshed `05-android-start-page.patch` apply **cleanly both individually and as sequential chain 04 -> 05** (verified in cloud workflow run `51053569780`). Archived `ALL-freecad-gui-android.patch` (71-file historical snapshot bundle) does not apply to current upstream and is kept for reference only.
- Coin3D `master` (`4aed145f...`): `coin-android/01`–`03` apply **sequentially and cleanly** (`03` refreshed for Coin's direct `eglBindAPI` calls).
- gl4es `master` (`afa2a346...`): `gl4es-glext-gles-align.patch` applies cleanly with `-p0`.

Live report is maintained in the issue labelled `upstream-verification` via `.github/workflows/verify-upstreams.yml` (manual dispatch). The published APKs on Releases remain the previous device-verified builds; full Qt/OCCT cross-compilation was not rerun here. All upstream refs are tracked daily by `tzhazuma/android-ports`.

