#!/usr/bin/env bash
# Linux (GitHub Actions ubuntu-latest) build driver for FreeCAD Android GUI.
# Stages are separate so CI can cache each one:
#   deps       FreeType + OpenCASCADE 7.9.3 + ICU 74.2 + Boost 1.86 + Xerces-C 3.3 + yaml-cpp
#   gl4es-coin gl4es (patched), GLU, Coin3D (patched)
#   python     host Python 3.11.9 + Android arm64-v8a CPython 3.11.9
#   fc-src     clone FreeCAD tag (default 26.3), init submodules, apply 04/05 patches
#   fc-config  CMake configure (Qt 6.8.3 + Python 3.11, Linux host adapted)
#   fc-build   cmake --build
#   stage      install tree -> android-app assets / jniLibs / libs.xml / entry shim
#   apk        gradle assembleDebug + verification
set -euo pipefail

STAGE="${1:?usage: linux-cloud-build.sh <stage>}"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

export WORK="${WORK:-${GITHUB_WORKSPACE:-$PWD}/work}"
export ABI=arm64-v8a API="${API:-24}" JOBS="${JOBS:-4}"
export ANDROID_HOME="${ANDROID_HOME:-/usr/local/lib/android/sdk}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}"
export NDK="$ANDROID_NDK_HOME"
export TOOLCHAIN="$NDK/build/cmake/android.toolchain.cmake"
export HOSTTAG=linux-x86_64
export BIN="$NDK/toolchains/llvm/prebuilt/$HOSTTAG/bin"
export SYSROOT="$NDK/toolchains/llvm/prebuilt/$HOSTTAG/sysroot"
export SRC="$WORK/src" DL="$WORK/dl" BUILD="$WORK/build"
export PREFIX="$WORK/prefix/arm64-v8a"
export PY_PREFIX="$WORK/prefix/py311-arm64-v8a"
export QT_ANDROID="$WORK/Qt/6.8.3/android_arm64_v8a"
export QT_HOST="$WORK/Qt/6.8.3/gcc_64"
export HOST_PY="$WORK/host-py311/bin/python3.11"
export FC_SRC="$SRC/FreeCAD"
export FC_BUILD="$BUILD/freecad"
export FC_INSTALL="$WORK/install/freecad"
export FREECAD_REF="${FREECAD_REF:-26.3}"
export CMAKE_BIN="${CMAKE_BIN:-$(command -v cmake)}"
mkdir -p "$DL" "$SRC" "$BUILD" "$PREFIX" "$WORK/gl-stubs"

log_tail() { echo "---- tail $1 ----"; tail -n "${2:-80}" "$1" || true; echo "----------------"; }

# ─────────────────────────────────────────────────────────────────────────────
deps() {
  if [ -f "$PREFIX/lib/libTKernel.so" ] && [ -f "$PREFIX/lib/libfreetype.a" ]; then
    echo "== [deps] FreeType + OCCT already installed, skipping =="
  else
  echo "== [deps] FreeType + OCCT via scripts/build-deps.sh =="
  set +e
  ANDROID_HOME="$ANDROID_HOME" ANDROID_NDK_HOME="$NDK" FREECAD_ANDROID_WORK="$WORK" \
    JOBS="$JOBS" GEN="-G Ninja" bash "$REPO_ROOT/scripts/build-deps.sh" > "$WORK/log-deps-occt.txt" 2>&1
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then log_tail "$WORK/log-deps-occt.txt" 100; exit $rc; fi
  tail -8 "$WORK/log-deps-occt.txt"
  fi

  if [ -f "$PREFIX/lib/libicuuc.a" ] && [ -f "$PREFIX/lib/libicui18n.a" ]; then
    echo "== [deps] ICU already installed, skipping =="
  else
  echo "== [deps] ICU 74.2 (host tools + android cross) =="
  ICU_SRC="$SRC/icu"
  if [ ! -d "$ICU_SRC/source" ]; then
    [ -f "$DL/icu4c.tgz" ] || curl -L --fail --retry 3 -o "$DL/icu4c.tgz" \
      "https://github.com/unicode-org/icu/releases/download/release-74-2/icu4c-74_2-src.tgz"
    mkdir -p "$ICU_SRC"; tar -xzf "$DL/icu4c.tgz" -C "$ICU_SRC" --strip-components=1
  fi
  HOSTPFX="$BUILD/icu-host-74.2"; HOSTBUILD="$BUILD/icu-host-build-74.2"; XBUILD="$BUILD/icu-arm64-v8a"
  if [ ! -x "$HOSTPFX/bin/genccode" ]; then
    rm -rf "$HOSTBUILD"; mkdir -p "$HOSTBUILD"; cd "$HOSTBUILD"
    env -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS "$ICU_SRC/source/configure" \
      --prefix="$HOSTPFX" --disable-samples --disable-tests > "$WORK/log-icu-host-conf.txt" 2>&1 || { log_tail "$WORK/log-icu-host-conf.txt" 60; exit 1; }
    make -j"$JOBS" > "$WORK/log-icu-host-make.txt" 2>&1 || { log_tail "$WORK/log-icu-host-make.txt" 60; exit 1; }
    make install > "$WORK/log-icu-host-install.txt" 2>&1
  fi
  rm -rf "$XBUILD"; mkdir -p "$XBUILD"; cd "$XBUILD"
  env PATH="$BIN:$PATH" \
    CC="$BIN/aarch64-linux-android${API}-clang" CXX="$BIN/aarch64-linux-android${API}-clang++" \
    AR="$BIN/llvm-ar" RANLIB="$BIN/llvm-ranlib" STRIP="$BIN/llvm-strip" \
    CFLAGS="-O2 -fPIC -D__ANDROID_API__=$API" CXXFLAGS="-O2 -fPIC -D__ANDROID_API__=$API" \
    "$ICU_SRC/source/configure" --host=aarch64-linux-android --with-cross-build="$HOSTBUILD" \
      --prefix="$PREFIX" --enable-static --disable-shared --disable-samples --disable-tests \
      --disable-extras --disable-layout --disable-icuio --disable-tools \
      > "$WORK/log-icu-x-conf.txt" 2>&1 || { log_tail "$WORK/log-icu-x-conf.txt" 80; exit 1; }
  make -j"$JOBS" > "$WORK/log-icu-x-make.txt" 2>&1 || { log_tail "$WORK/log-icu-x-make.txt" 80; exit 1; }
  make install > "$WORK/log-icu-x-install.txt" 2>&1
  echo "ICU libs: $(ls "$PREFIX"/lib/libicu*.a 2>/dev/null | wc -l)"
  fi

  echo "== [deps] Boost 1.86 + Xerces-C 3.3 + yaml-cpp 0.8.0 =="
  XERCES_VER=3.3.0
  if [ -f "$PREFIX/lib/libboost_program_options.a" ] && [ -f "$PREFIX/lib/libxerces-c.a" ] && [ -f "$PREFIX/lib/libyaml-cpp.a" ]; then
    echo "== [deps] Boost/Xerces/yaml-cpp already installed, skipping =="
    echo "prefix libs: $(ls "$PREFIX"/lib/*.so "$PREFIX"/lib/*.a 2>/dev/null | wc -l)"
    return 0
  fi
  if [ ! -d "$SRC/boost-1_86_0" ]; then
    [ -f "$DL/boost.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/boost.tar.gz" \
      "https://github.com/boostorg/boost/releases/download/boost-1.86.0/boost-1.86.0-cmake.tar.gz"
    tar -xzf "$DL/boost.tar.gz" -C "$SRC"
  fi
  BOOST_SRC="$(ls -d "$SRC"/boost-* 2>/dev/null | head -1)"
  rm -rf "$BUILD/boost-arm64-v8a"
  "$CMAKE_BIN" -G Ninja -S "$BOOST_SRC" -B "$BUILD/boost-arm64-v8a" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=OFF -DBOOST_INCLUDE_LIBRARIES="program_options;regex;thread;date_time" \
    -DBOOST_RUNTIME_LINK=ON > "$WORK/log-boost-conf.txt" 2>&1 || { log_tail "$WORK/log-boost-conf.txt" 60; exit 1; }
  "$CMAKE_BIN" --build "$BUILD/boost-arm64-v8a" --target install -j"$JOBS" > "$WORK/log-boost-make.txt" 2>&1 || { log_tail "$WORK/log-boost-make.txt" 80; exit 1; }

  if [ ! -d "$SRC/xerces-c-$XERCES_VER" ]; then
    [ -f "$DL/xerces.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/xerces.tar.gz" \
      "https://github.com/apache/xerces-c/archive/refs/tags/v${XERCES_VER}.tar.gz"
    tar -xzf "$DL/xerces.tar.gz" -C "$SRC"
  fi
  rm -rf "$BUILD/xerces-arm64-v8a"
  # Android bionic has no linkable iconv_open() for CMake's gnuiconv probe, so use the
  # ICU transcoder against our static ICU build in $PREFIX.
  "$CMAKE_BIN" -G Ninja -S "$SRC/xerces-c-$XERCES_VER" -B "$BUILD/xerces-arm64-v8a" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=OFF -Dnetwork=OFF -Dtranscoder=icu -Dthreads=ON \
    -DCMAKE_PREFIX_PATH="$PREFIX" -DCMAKE_FIND_ROOT_PATH="$PREFIX" \
    -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
    -DICU_ROOT="$PREFIX" \
    > "$WORK/log-xerces-conf.txt" 2>&1 || { log_tail "$WORK/log-xerces-conf.txt" 80; exit 1; }
  "$CMAKE_BIN" --build "$BUILD/xerces-arm64-v8a" --target install -j"$JOBS" > "$WORK/log-xerces-make.txt" 2>&1 || { log_tail "$WORK/log-xerces-make.txt" 80; exit 1; }

  if [ ! -d "$SRC/yaml-cpp-0.8.0" ]; then
    [ -f "$DL/yaml-cpp.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/yaml-cpp.tar.gz" \
      "https://github.com/jbeder/yaml-cpp/archive/refs/tags/0.8.0.tar.gz"
    tar -xzf "$DL/yaml-cpp.tar.gz" -C "$SRC"
  fi
  rm -rf "$BUILD/yaml-cpp-arm64-v8a"
  "$CMAKE_BIN" -G Ninja -S "$SRC/yaml-cpp-0.8.0" -B "$BUILD/yaml-cpp-arm64-v8a" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DBUILD_SHARED_LIBS=OFF -DYAML_CPP_BUILD_TESTS=OFF -DYAML_CPP_BUILD_TOOLS=OFF \
    > "$WORK/log-yaml-conf.txt" 2>&1 || { log_tail "$WORK/log-yaml-conf.txt" 60; exit 1; }
  "$CMAKE_BIN" --build "$BUILD/yaml-cpp-arm64-v8a" --target install -j"$JOBS" > "$WORK/log-yaml-make.txt" 2>&1 || { log_tail "$WORK/log-yaml-make.txt" 80; exit 1; }

  echo "prefix libs: $(ls "$PREFIX"/lib/*.so "$PREFIX"/lib/*.a 2>/dev/null | wc -l)"
}

# ─────────────────────────────────────────────────────────────────────────────
gl4es_coin() {
  # FreeCAD's SetupOpenGL (find_package(OpenGL)) needs GL/gl.h + GL/glu.h in the prefix
  # (OPENGL_INCLUDE_DIR); provide gl4es' GL headers and GLU headers there.
  if [ -d "$SRC/gl4es-master/include/GL" ]; then
    mkdir -p "$PREFIX/include"
    cp -rf "$SRC/gl4es-master/include/GL" "$PREFIX/include/"
    if [ -d "$SRC/GLU-master/include/GL" ]; then
      cp -rn "$SRC/GLU-master/include/GL/"* "$PREFIX/include/GL/" 2>/dev/null || true
    fi
  fi
  # Boost: the first boost cmake install only copied headers of the 4 compiled libs
  # (program_options/regex/thread/date_time), but FreeCAD includes other header-only
  # Boost components (e.g. boost/iostreams/categories.hpp in src/Base/Reader.h).
  # Install the full header tree and build libboost_iostreams as well.
  if [ ! -f "$PREFIX/include/boost/iostreams/categories.hpp" ] || [ ! -f "$PREFIX/lib/libboost_iostreams.a" ]; then
    echo "== [gl4es-coin] Boost full headers + iostreams =="
    BOOST_SRC="$(ls -d "$SRC"/boost-1.86.0* 2>/dev/null | head -1 || true)"
    if [ -z "$BOOST_SRC" ] || [ ! -d "$BOOST_SRC/libs" ]; then
      [ -f "$DL/boost.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/boost.tar.gz" \
        "https://github.com/boostorg/boost/releases/download/boost-1.86.0/boost-1.86.0-cmake.tar.gz"
      tar -xzf "$DL/boost.tar.gz" -C "$SRC"
      BOOST_SRC="$(ls -d "$SRC"/boost-1.86.0* 2>/dev/null | head -1)"
    fi
    mkdir -p "$PREFIX/include"
    if [ -d "$BOOST_SRC/boost" ]; then
      cp -a "$BOOST_SRC/boost" "$PREFIX/include/"
    elif [ -d "$BOOST_SRC/libs" ]; then
      # the -cmake release archive keeps headers per library under libs/*/include/boost
      find "$BOOST_SRC/libs" -type d -name include -print0 | while IFS= read -r -d '' d; do
        cp -a "$d/." "$PREFIX/include/" 2>/dev/null || true
      done
    else
      echo "ERROR: boost source not usable under $BOOST_SRC"; exit 1
    fi
    [ -f "$PREFIX/include/boost/iostreams/categories.hpp" ] || { echo "ERROR: boost/iostreams headers missing after copy"; exit 1; }
    if [ ! -f "$PREFIX/lib/libboost_iostreams.a" ]; then
      rm -rf "$BUILD/boost-io-arm64-v8a"
      "$CMAKE_BIN" -G Ninja -S "$BOOST_SRC" -B "$BUILD/boost-io-arm64-v8a" \
        -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
        -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DBUILD_SHARED_LIBS=OFF -DBOOST_INCLUDE_LIBRARIES="iostreams" -DBOOST_RUNTIME_LINK=ON \
        > "$WORK/log-boost-io-conf.txt" 2>&1 || { log_tail "$WORK/log-boost-io-conf.txt" 60; exit 1; }
      "$CMAKE_BIN" --build "$BUILD/boost-io-arm64-v8a" --target install -j"$JOBS" > "$WORK/log-boost-io-make.txt" 2>&1 || { log_tail "$WORK/log-boost-io-make.txt" 80; exit 1; }
    fi
    echo "boost headers: $(ls "$PREFIX/include/boost/iostreams/categories.hpp") iostreams: $(ls "$PREFIX/lib/libboost_iostreams.a" 2>/dev/null || echo static-or-missing)"
  fi

  # FreeCAD links static libicuuc.a + libicui18n.a but not libicudata.a (FindICU has no
  # data component), and static archives don't pull siblings via DT_NEEDED, so
  # icudt74_dat stays undefined. Merge the data objects into both archives.
  if [ -f "$PREFIX/lib/libicudata.a" ] && [ ! -f "$PREFIX/.icu-data-merged" ]; then
    echo "== [gl4es-coin] merge ICU data objects into libicuuc.a/libicui18n.a =="
    rm -rf "$BUILD/icudata-x"; mkdir -p "$BUILD/icudata-x"
    (cd "$BUILD/icudata-x" && "$BIN/llvm-ar" x "$PREFIX/lib/libicudata.a")
    for a in libicuuc.a libicui18n.a; do
      "$BIN/llvm-ar" rs "$PREFIX/lib/$a" "$BUILD/icudata-x"/*.o
    done
    touch "$PREFIX/.icu-data-merged"
    echo "merged $(ls "$BUILD/icudata-x" | wc -l) ICU data objects"
  fi
  [ -f "$PREFIX/lib/libicudata.a" ] || echo "NOTE: libicudata.a not present in prefix"

  # Android bionic has no libpthread (pthreads live in libc), but FreeCAD's SetupBoost
  # appends `pthread` to Boost_LIBRARIES on every UNIX, so the link asks for -lpthread.
  # Provide an empty archive in the prefix so ld.lld resolves it as a no-op.
  if [ ! -f "$PREFIX/lib/libpthread.a" ]; then
    echo 'static int __fc_pthread_stub_dummy;' > "$WORK/pthread_stub.c"
    "$BIN/aarch64-linux-android${API}-clang" -c "$WORK/pthread_stub.c" -o "$BUILD/pthread_stub.o"
    "$BIN/llvm-ar" rcs "$PREFIX/lib/libpthread.a" "$BUILD/pthread_stub.o"
    echo "created stub $PREFIX/lib/libpthread.a"
  fi
  # FreeCAD's link lines pass a bare -lpthread with no -L$PREFIX/lib, and the NDK clang
  # driver does not honour LIBRARY_PATH for this; drop the stub into the sysroot library
  # search dirs (the SDK is user-writable on the runner) so ld.lld finds it by default.
  for d in "$SYSROOT/usr/lib/aarch64-linux-android/$API" "$SYSROOT/usr/lib/aarch64-linux-android"; do
    if [ -d "$d" ] && [ ! -e "$d/libpthread.a" ] && [ ! -e "$d/libpthread.so" ]; then
      cp -f "$PREFIX/lib/libpthread.a" "$d/libpthread.a" && echo "sysroot stub -> $d/libpthread.a"
    fi
  done

  # HarfBuzz (freecad SetupFreeType requires libharfbuzz + include/harfbuzz/hb.h)
  if [ ! -f "$PREFIX/lib/libharfbuzz.a" ] && [ ! -f "$PREFIX/lib/libharfbuzz.so" ]; then
    echo "== [gl4es-coin] HarfBuzz 10.0.1 =="
    HB_VER=10.0.1
    if [ ! -d "$SRC/harfbuzz-$HB_VER" ]; then
      [ -f "$DL/harfbuzz.tar.xz" ] || curl -L --fail --retry 3 -o "$DL/harfbuzz.tar.xz" \
        "https://github.com/harfbuzz/harfbuzz/releases/download/$HB_VER/harfbuzz-$HB_VER.tar.xz"
      tar -xJf "$DL/harfbuzz.tar.xz" -C "$SRC"
    fi
    rm -rf "$BUILD/harfbuzz-arm64-v8a"
    "$CMAKE_BIN" -G Ninja -S "$SRC/harfbuzz-$HB_VER" -B "$BUILD/harfbuzz-arm64-v8a" \
      -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
      -DBUILD_SHARED_LIBS=OFF -DHB_HAVE_FREETYPE=ON -DHB_HAVE_GLIB=OFF -DHB_HAVE_ICU=OFF \
      -DHB_HAVE_GRAPHITE2=OFF -DHB_HAVE_CAIRO=OFF -DHB_HAVE_CORETEXT=OFF \
      -DFREETYPE_LIBRARY="$PREFIX/lib/libfreetype.a" -DFREETYPE_INCLUDE_DIRS="$PREFIX/include/freetype2" \
      -DCMAKE_PREFIX_PATH="$PREFIX" -DCMAKE_FIND_ROOT_PATH="$PREFIX" \
      -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH \
      > "$WORK/log-harfbuzz-conf.txt" 2>&1 || { log_tail "$WORK/log-harfbuzz-conf.txt" 60; exit 1; }
    "$CMAKE_BIN" --build "$BUILD/harfbuzz-arm64-v8a" --target install -j"$JOBS" > "$WORK/log-harfbuzz-make.txt" 2>&1 || { log_tail "$WORK/log-harfbuzz-make.txt" 80; exit 1; }
    ls -la "$PREFIX/lib/libharfbuzz"* "$PREFIX/include/harfbuzz/hb.h"
  fi
  # FreeCAD 26.3 with FREECAD_USE_EXTERNAL_COIN_PIVY=OFF builds and uses its bundled
  # src/3rdParty/coin (target Coin). An external coin3d/coin install in the prefix shadows
  # the bundled Coin headers (different SbPList ABI: SbPList::invalidIndex/expandindex are
  # undefined at libFreeCADGui link), so remove the external Coin from the prefix.
  if [ -d "$PREFIX/include/Inventor" ] || [ -f "$PREFIX/lib/libCoin.so" ]; then
    echo "== [gl4es-coin] removing external Coin from prefix (FreeCAD uses bundled 3rdParty/coin) =="
    rm -rf "$PREFIX/include/Inventor" "$PREFIX/lib/libCoin.so"* "$PREFIX/lib/cmake/Coin"* \
           "$PREFIX/share/Coin"* "$PREFIX/lib/pkgconfig/Coin"* 2>/dev/null || true
  fi
  if [ -f "$PREFIX/lib/libGLU.so" ] && [ -f "$PREFIX/lib/libGL.so" ] && [ -d "$SRC/gl4es-master" ]; then
    echo "== [gl4es-coin] gl4es/GLU/GLX already installed, skipping external Coin build =="
    return 0
  fi
  echo "== [gl4es-coin] gl4es pinned afa2a346 + patch =="
  GL4ES_SHA=afa2a3466a91b6e84c284e95e7586107c4cbd869
  if [ ! -d "$SRC/gl4es-master" ]; then
    [ -f "$DL/gl4es.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/gl4es.tar.gz" \
      "https://github.com/ptitSeb/gl4es/archive/$GL4ES_SHA.tar.gz"
    tar -xzf "$DL/gl4es.tar.gz" -C "$SRC"
    mv "$SRC/gl4es-$GL4ES_SHA" "$SRC/gl4es-master"
    (cd "$SRC/gl4es-master" && patch -p0 --forward < "$REPO_ROOT/patches/freecad-gui/gl4es-glext-gles-align.patch") || true
    grep -q "const GLchar \*const\*string" "$SRC/gl4es-master/include/GL/glext.h" || { echo "gl4es patch not applied"; exit 1; }
  fi
  rm -rf "$BUILD/gl4es-arm64-v8a"
  "$CMAKE_BIN" -G Ninja -S "$SRC/gl4es-master" -B "$BUILD/gl4es-arm64-v8a" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM="android-$API" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DNOX11=ON -DNO_GBM=ON -DDEFAULT_ES=2 > "$WORK/log-gl4es-conf.txt" 2>&1 || { log_tail "$WORK/log-gl4es-conf.txt" 60; exit 1; }
  ninja -C "$BUILD/gl4es-arm64-v8a" -j"$JOBS" > "$WORK/log-gl4es-make.txt" 2>&1 || { log_tail "$WORK/log-gl4es-make.txt" 80; exit 1; }
  cp -f "$SRC/gl4es-master/lib/libGL.so.1" "$WORK/gl-stubs/libGL.so"
  cp -f "$SRC/gl4es-master/lib/libGL.so.1" "$PREFIX/lib/libGL.so"

  echo "== [gl4es-coin] GLU =="
  if [ ! -d "$SRC/GLU-master" ]; then
    [ -f "$DL/glu.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/glu.tar.gz" \
      "https://github.com/ptitSeb/GLU/archive/refs/heads/master.tar.gz"
    tar -xzf "$DL/glu.tar.gz" -C "$SRC"
  fi
  G="$SRC/GLU-master"; rm -rf "$BUILD/glu-arm64-v8a"; mkdir -p "$BUILD/glu-arm64-v8a"
  for f in $(find "$G/src" -name '*.c' | sort); do
    o="$BUILD/glu-arm64-v8a/$(echo "$f" | tr '/' '_').o"
    "$BIN/aarch64-linux-android${API}-clang" --target=aarch64-none-linux-android${API} --sysroot="$SYSROOT" \
      -fPIC -O2 -std=gnu99 -fsigned-char -DLIBRARYBUILD -DHAVE_CONFIG_H \
      -I"$G/include" -I"$G/src/include" -I"$G/src/libutil" -I"$G/src/libtess" \
      -I"$G/src/libnurbs/internals" -I"$G/src/libnurbs/nurbtess" -c "$f" -o "$o" 2>/dev/null || true
  done
  "$BIN/aarch64-linux-android${API}-clang" --target=aarch64-none-linux-android${API} --sysroot="$SYSROOT" \
    -shared -Wl,-soname,libGLU.so -o "$BUILD/glu-arm64-v8a/libGLU.so" "$BUILD/glu-arm64-v8a"/*.o
  cp -f "$BUILD/glu-arm64-v8a/libGLU.so" "$WORK/gl-stubs/libGLU.so"
  cp -f "$BUILD/glu-arm64-v8a/libGLU.so" "$PREFIX/lib/libGLU.so"

  echo "== [gl4es-coin] Coin3D coin3d/coin@4aed145f + patches 01-03 =="
  COIN_SHA=4aed145f7c3b1b5d1b39fb625695b53e3dfa9720
  if [ ! -d "$SRC/coin" ]; then
    [ -f "$DL/coin.tar.gz" ] || curl -L --fail --retry 3 -o "$DL/coin.tar.gz" \
      "https://github.com/coin3d/coin/archive/$COIN_SHA.tar.gz"
    tar -xzf "$DL/coin.tar.gz" -C "$SRC"; mv "$SRC/coin-$COIN_SHA" "$SRC/coin"
    for p in 01-cmake-android-gles.patch 02-gl-headers-use-gl4es.patch 03-egl-bind-gles-on-android.patch; do
      (cd "$SRC/coin" && patch -p1 --forward < "$REPO_ROOT/patches/coin-android/$p") || { echo "coin patch $p failed"; exit 1; }
    done
  fi
  GI="$SRC/gl4es-master/include"; UI="$SRC/GLU-master/include"
  rm -rf "$BUILD/coin-arm64-v8a"
  # Coin's EGL glue calls eglGetPlatformDisplay (EGL 1.5, available in Android libEGL since
  # API 29); build Coin at API 31 (the app's minSdk is 31) so the stub exports it.
  "$CMAKE_BIN" -G Ninja -S "$SRC/coin" -B "$BUILD/coin-arm64-v8a" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM="android-31" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_FIND_ROOT_PATH="$PREFIX" -DCMAKE_PREFIX_PATH="$PREFIX" \
    -DCOIN_BUILD_SHARED_LIBS=ON -DCOIN_BUILD_TESTS=OFF -DCOIN_BUILD_EXAMPLES=OFF \
    -DCOIN_BUILD_DOCUMENTATION=OFF -DHAVE_SOUND=OFF -DHAVE_3DS_IMPORT_CAPABILITIES=OFF \
    -DCOIN_BUILD_EGL=ON -DCOIN_BUILD_GLX=OFF \
    -DCMAKE_CXX_FLAGS="-I$GI -I$UI" -DCMAKE_C_FLAGS="-I$GI -I$UI" \
    -DCMAKE_SHARED_LINKER_FLAGS="-L$WORK/gl-stubs -lGL -lGLU" \
    -DCMAKE_EXE_LINKER_FLAGS="-L$WORK/gl-stubs -lGL -lGLU" \
    > "$WORK/log-coin-conf.txt" 2>&1 || { log_tail "$WORK/log-coin-conf.txt" 80; exit 1; }
  ninja -C "$BUILD/coin-arm64-v8a" -j"$JOBS" > "$WORK/log-coin-make.txt" 2>&1 || { log_tail "$WORK/log-coin-make.txt" 80; exit 1; }
  ninja -C "$BUILD/coin-arm64-v8a" install > "$WORK/log-coin-install.txt" 2>&1 || { log_tail "$WORK/log-coin-install.txt" 40; exit 1; }
  ls -la "$PREFIX/lib/libCoin"* 2>/dev/null || true
}

# ─────────────────────────────────────────────────────────────────────────────
python_stage() {
  PY_VER=3.11.9
  if [ -f "$PY_PREFIX/lib/libpython3.11.so" ] && [ -x "$HOST_PY" ] && [ -d "$PY_PREFIX/include/python3.11" ]; then
    echo "== [python] already installed, skipping =="
    "$HOST_PY" -V
    return 0
  fi
  echo "== [python] Python $PY_VER tarball =="
  if [ ! -d "$SRC/cpython-$PY_VER" ]; then
    [ -f "$DL/Python-$PY_VER.tgz" ] || curl -L --fail --retry 3 -o "$DL/Python-$PY_VER.tgz" \
      "https://www.python.org/ftp/python/$PY_VER/Python-$PY_VER.tgz"
    tar -xzf "$DL/Python-$PY_VER.tgz" -C "$SRC"
    mv "$SRC/Python-$PY_VER" "$SRC/cpython-$PY_VER"
  fi
  if [ ! -x "$HOST_PY" ]; then
    echo "== [python] host build =="
    rm -rf "$BUILD/python-host"; mkdir -p "$BUILD/python-host"; cd "$BUILD/python-host"
    env -u CC -u CXX -u CFLAGS -u CXXFLAGS -u LDFLAGS "$SRC/cpython-$PY_VER/configure" \
      --prefix="$WORK/host-py311" --without-ensurepip --disable-test-modules > "$WORK/log-pyhost-conf.txt" 2>&1 || { log_tail "$WORK/log-pyhost-conf.txt" 60; exit 1; }
    make -j"$JOBS" > "$WORK/log-pyhost-make.txt" 2>&1 || { log_tail "$WORK/log-pyhost-make.txt" 60; exit 1; }
    make install > "$WORK/log-pyhost-install.txt" 2>&1
  fi
  "$HOST_PY" -V

  echo "== [python] cross build (aarch64-linux-android) =="
  mkdir -p "$WORK/xtools"
  ln -sf "$BIN/llvm-readelf" "$WORK/xtools/aarch64-linux-android-readelf"
  ln -sf "$BIN/llvm-nm" "$WORK/xtools/aarch64-linux-android-nm"
  ln -sf "$BIN/llvm-ar" "$WORK/xtools/aarch64-linux-android-ar"
  ln -sf "$BIN/llvm-ranlib" "$WORK/xtools/aarch64-linux-android-ranlib"
  cat > "$WORK/config.site" <<'CS'
ac_cv_file__dev_ptmx=yes
ac_cv_file__dev_ptc=no
ac_cv_buggy_getaddrinfo=no
ac_cv_little_endian_double=yes
ac_cv_func_getpgrp_void=yes
ac_cv_func_setpgrp_void=yes
ac_cv_pthread_is_default=yes
ac_cv_posix_semaphores_enabled=yes
ac_cv_computed_gotos=yes
ac_cv_func_vfork=no
ac_cv_func_fork_works=yes
ac_cv_func_duplocale=yes
ac_cv_func_uselocale=yes
ac_cv_func_newlocale=yes
ac_cv_func_freelocale=yes
ac_cv_func_langinfo=yes
ac_cv_func_wcsftime=yes
ac_cv_func_getrandom=yes
ac_cv_func_prlimit=yes
ac_cv_func_preadv=yes
ac_cv_func_pwritev=yes
ac_cv_func_getpwent=yes
ac_cv_func_setpwent=yes
ac_cv_func_endpwent=yes
ac_cv_func_getgrent=yes
ac_cv_func_setgrent=yes
ac_cv_func_endgrent=yes
ac_cv_rshift_extends_sign=1
ac_cv_broken_memrchr=no
ac_cv_broken_sem_getvalue=no
ac_cv_have_chflags=no
ac_cv_have_lchflags=no
ac_cv_func_clock_gettime=yes
ac_cv_func_clock_settime=yes
ac_cv_func_clock_getres=yes
ac_cv_func_pthread_condattr_setclock=yes
ac_cv_func_pthread_sigmask=yes
ac_cv_func_sigaction=yes
ac_cv_func_sigaltstack=yes
ac_cv_func_sigfillset=yes
ac_cv_func_siginterrupt=yes
ac_cv_func_sigwait=yes
ac_cv_func_sigwaitinfo=yes
ac_cv_func_ctermid=yes
ac_cv_func_gethostbyname_r=yes
ac_cv_func_getnameinfo=yes
ac_cv_func_inet_pton=yes
ac_cv_func_inet_aton=yes
ac_cv_func_inet_ntop=yes
ac_cv_func_sethostname=yes
ac_cv_func_gethostname=yes
ac_cv_func_sendfile=yes
ac_cv_func_futimesat=yes
ac_cv_func_futimens=yes
ac_cv_func_utimensat=yes
CS
  rm -rf "$BUILD/python-cross"; mkdir -p "$BUILD/python-cross"; cd "$BUILD/python-cross"
  # -fPIC is mandatory: the Android cross configure does not add it automatically, and
  # without it linking libpython3.11.so fails with R_AARCH64_*_PREL_PG_HI21 relocations.
  env CONFIG_SITE="$WORK/config.site" PATH="$WORK/xtools:$PATH" \
    CC="$BIN/aarch64-linux-android31-clang" CXX="$BIN/aarch64-linux-android31-clang++" \
    AR="$BIN/llvm-ar" RANLIB="$BIN/llvm-ranlib" READELF="$WORK/xtools/aarch64-linux-android-readelf" \
    CFLAGS="-O2 -fPIC" CXXFLAGS="-O2 -fPIC" LDFLAGS="-Wl,-z,max-page-size=16384" \
    "$SRC/cpython-$PY_VER/configure" \
      --build=x86_64-pc-linux-gnu --host=aarch64-linux-android \
      --with-build-python="$HOST_PY" --enable-shared --without-ensurepip --disable-test-modules \
      --prefix="$PY_PREFIX" > "$WORK/log-pycross-conf.txt" 2>&1 || { log_tail "$WORK/log-pycross-conf.txt" 80; tail -n 30 "$BUILD/python-cross/config.log" 2>/dev/null || true; exit 1; }
  make -j"$JOBS" > "$WORK/log-pycross-make.txt" 2>&1 || { log_tail "$WORK/log-pycross-make.txt" 80; exit 1; }
  make install > "$WORK/log-pycross-install.txt" 2>&1 || { log_tail "$WORK/log-pycross-install.txt" 60; exit 1; }
  echo "libpython: $(ls -la "$PY_PREFIX"/lib/libpython3.11.so* 2>/dev/null | head -3)"

  echo "== [python] _socket extension (STATUS 2026-10-22 recipe) =="
  mkdir -p "$PY_PREFIX/lib/python3.11/lib-dynload"
  sed 's/#ifdef AF_VSOCK/#if defined(AF_VSOCK) \&\& defined(_IO)/' "$SRC/cpython-$PY_VER/Modules/socketmodule.c" > "$WORK/socketmodule_android.c"
  (cd "$SRC/cpython-$PY_VER" && "$BIN/aarch64-linux-android31-clang" -shared -fPIC -O2 \
     -IModules -I"$PY_PREFIX/include/python3.11" -IInclude -IInclude/internal \
     "$WORK/socketmodule_android.c" -o "$PY_PREFIX/lib/python3.11/lib-dynload/_socket.cpython-311-aarch64-linux-android.so") \
     > "$WORK/log-pysocket.txt" 2>&1 || log_tail "$WORK/log-pysocket.txt" 40
}

# ─────────────────────────────────────────────────────────────────────────────
fc_src() {
  echo "== [fc-src] FreeCAD $FREECAD_REF =="
  if [ ! -d "$FC_SRC/.git" ]; then
    git clone --depth 1 --branch "$FREECAD_REF" https://github.com/FreeCAD/FreeCAD.git "$FC_SRC" \
      > "$WORK/log-fc-clone.txt" 2>&1 || { log_tail "$WORK/log-fc-clone.txt" 40; exit 1; }
  fi
  cd "$FC_SRC"
  git rev-parse HEAD | tee "$WORK/freecad-commit.txt"
  git submodule update --init --recursive --depth 1 > "$WORK/log-fc-submodules.txt" 2>&1 || { log_tail "$WORK/log-fc-submodules.txt" 60; exit 1; }
  # Deterministic source stage: discard any edits from earlier runs (patch application and
  # libc++ source sweeps) before re-applying them, so a bad sweep can never persist in cache.
  git checkout -- . 2>/dev/null || true
  git submodule foreach --quiet --recursive 'git checkout -- .' 2>/dev/null || true
  for p in 04-saf-file-dialog.patch 05-android-start-page.patch; do
    if git apply --check "$REPO_ROOT/patches/freecad-gui/$p" 2>/dev/null; then
      git apply "$REPO_ROOT/patches/freecad-gui/$p"; echo "applied $p"
    elif git apply --reverse --check "$REPO_ROOT/patches/freecad-gui/$p" 2>/dev/null; then
      echo "already applied $p"
    else
      echo "ERROR: patch $p does not apply"; exit 1
    fi
  done
  # libc++ (NDK) rejects a defaulted destructor in the header when the class holds a
  # std::unique_ptr<Ui_*> with only a forward-declared Ui class (libstdc++ defers it).
  # Sweep every FreeCAD header with that pattern and move the destructor definition
  # into the matching .cpp after its ui_*.h include (idempotent).
  python3 - "$FC_SRC/src" <<'PYEOF'
import os, re, sys
root = sys.argv[1]
patched = 0

def enclosing_class(src, pos):
    # class/struct definition at the start of a line (comments like "* This class implements"
    # must not match; an unanchored regex previously matched the word "implements").
    best = None
    for m in re.finditer(r"(?m)^[ \t]*(?:class|struct)\s+(\w+)[^\n;{}]*\n?[ \t]*\{", src[:pos]):
        best = m
    return best

for dirpath, dirs, files in os.walk(root):
    dirs[:] = [d for d in dirs if d not in (".git",)]
    for fn in files:
        if not fn.endswith(".h"):
            continue
        hp = os.path.join(dirpath, fn)
        try:
            hsrc = open(hp, encoding="utf-8", errors="ignore").read()
        except Exception:
            continue
        if "std::unique_ptr<Ui_" not in hsrc:
            continue
        cpp = os.path.join(dirpath, fn[:-2] + ".cpp")
        if not os.path.isfile(cpp):
            continue
        csrc = open(cpp, encoding="utf-8", errors="ignore").read()
        todo = []
        # 1) destructors defaulted in the header (with or without override/virtual)
        while True:
            m = re.search(r"(?:virtual\s+)?~(\w+)\(\)\s*(?:override\s*)?=\s*default;", hsrc)
            if not m:
                break
            cls = m.group(1)
            repl = f"~{cls}() override;" if "override" in m.group(0) else f"~{cls}();"
            hsrc = hsrc[:m.start()] + repl + hsrc[m.end():]
            todo.append(cls)
        # 2) classes holding unique_ptr<Ui_*> with no destructor declared at all
        inserts = []
        for mm in list(re.finditer(r"std::unique_ptr<(Ui_\w+)>", hsrc)):
            cm = enclosing_class(hsrc, mm.start())
            if not cm:
                continue
            cls = cm.group(2)
            region = hsrc[cm.end():mm.start()]
            if re.search(r"~\s*" + re.escape(cls) + r"\s*\(", region):
                continue
            pub = re.search(r"\bpublic\s*:", region)
            inspos = cm.end() + pub.end() if pub else cm.end()
            inserts.append((inspos, cls))
        for inspos, cls in sorted(inserts, key=lambda t: -t[0]):
            hsrc = hsrc[:inspos] + f"\n    ~{cls}();" + hsrc[inspos:]
            todo.append(cls)
        if not todo:
            continue
        open(hp, "w").write(hsrc)
        for cls in dict.fromkeys(todo):
            if f"{cls}::~{cls}() = default;" in csrc:
                continue
            mo = re.search(r'#include\s+"moc_[^"]+"', csrc)
            um = re.search(r"std::unique_ptr<(Ui_\w+)>", hsrc)
            ui_inc = f'#include "ui_{um.group(1)[3:]}.h"\n' if um else ""
            us = re.search(r"using\s+namespace\s+([\w:]+)\s*;", csrc)
            if us:
                ns = us.group(1)
            else:
                nsm = re.findall(r"^namespace\s+([\w:]+)", hsrc, re.M)
                ns = nsm[-1] if nsm else None
            qual = (ns + "::") if ns else ""
            defline = f"{qual}{cls}::~{cls}() = default;\n\n"
            if mo:
                csrc = csrc.replace(mo.group(0), ui_inc + defline + mo.group(0), 1)
            else:
                csrc += "\n" + ui_inc + defline
            patched += 1
            print("dtor defined out-of-line:", cls, os.path.relpath(hp, root))
        open(cpp, "w").write(csrc)
print("headers patched for libc++ incomplete Ui unique_ptr:", patched)
PYEOF
  # libc++ 19 std::formatter requirements:
  #  * formatter::format must accept the templated format context (concept checks
  #    with basic_format_context<char*, char>), so make it a template on Ctx.
  #  * Value.h:391 formats a Value inside Value.h BEFORE the std::formatter<Value>
  #    specialization at the end of the file exists -> pass found->toString().
  python3 - "$FC_SRC/src/Gui/StyleParameters/Value.h" <<'PYEOF'
import sys
p = sys.argv[1]
src = open(p).read()
orig = src
src = src.replace(
    'Diagnostics::report("Argument \'{}\' must be {}, got {}", name, valueTypeName<T>(), *found);',
    'Diagnostics::report("Argument \'{}\' must be {}, got {}", name, valueTypeName<T>(), found->toString());')
src = src.replace(
    "    auto format(const Gui::StyleParameters::Value& value, std::format_context& ctx) const\n",
    "    template <class Ctx>\n    auto format(const Gui::StyleParameters::Value& value, Ctx& ctx) const\n")
if src != orig:
    open(p, "w").write(src)
    print("patched Value.h for libc++ std::formatter")
else:
    print("Value.h already patched")
PYEOF
  echo "submodules: $(git submodule status | wc -l)"
}

# ─────────────────────────────────────────────────────────────────────────────
fc_config() {
  # FreeCAD's link lines reference bare `-lpthread` (bionic stub archive lives in
  # $PREFIX/lib) without a -L for the prefix, so expose the prefix through the driver's
  # library search path.
  export LIBRARY_PATH="$PREFIX/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
  # Eigen3 is header-only; place the host package's headers + CMake config inside the
  # cross prefix (the NDK toolchain restricts find_package to CMAKE_FIND_ROOT_PATH).
  # Do this BEFORE the skip guard: ninja may regenerate build.ninja during the build.
  if [ ! -f "$PREFIX/include/eigen3/Eigen/src/Core/util/Macros.h" ] && [ -d /usr/include/eigen3 ]; then
    mkdir -p "$PREFIX/include" "$PREFIX/share/eigen3"
    cp -r /usr/include/eigen3 "$PREFIX/include/eigen3"
    [ -d /usr/share/eigen3/cmake ] && cp -r /usr/share/eigen3/cmake "$PREFIX/share/eigen3/cmake"
    echo "installed Eigen3 headers into prefix"
  fi
  if [ -f "$FC_BUILD/build.ninja" ] && [ -f "$FC_BUILD/CMakeCache.txt" ] \
     && grep -q "^BUILD_DYNAMIC_LINK_PYTHON:BOOL=ON" "$FC_BUILD/CMakeCache.txt"; then
    echo "== [fc-config] existing build.ninja (with BUILD_DYNAMIC_LINK_PYTHON=ON) found, skipping configure =="
    return 0
  fi
  echo "== [fc-config] FreeCAD configure =="
  for p in "$QT_ANDROID/lib/cmake/Qt6/Qt6Config.cmake" "$QT_HOST/libexec/moc" \
           "$PY_PREFIX/lib/libpython3.11.so" "$PY_PREFIX/include/python3.11/Python.h" \
           "$HOST_PY" "$TOOLCHAIN" "$PREFIX/lib/libCoin.so" "$PREFIX/lib/libTKernel.so"; do
    [ -e "$p" ] || { echo "missing required path: $p"; exit 1; }
  done
  "$BIN/llvm-readelf" -Ws "$PY_PREFIX/lib/libpython3.11.so" > "$WORK/py-symbols.txt" 2>/dev/null \
    || { echo "ERROR: llvm-readelf failed on $PY_PREFIX/lib/libpython3.11.so"; exit 1; }
  grep -q "PyObject_Type" "$WORK/py-symbols.txt" \
    || { echo "ERROR: $PY_PREFIX/lib/libpython3.11.so does not export PyObject_Type"; exit 1; }
  echo "libpython symbols: $(grep -c ' FUNC ' "$WORK/py-symbols.txt") funcs, PyObject_Type exported"
  # Reconfigure IN PLACE when a previous build tree exists so compiled objects survive.
  if [ ! -f "$FC_BUILD/build.ninja" ]; then rm -rf "$FC_BUILD"; fi
  mkdir -p "$FC_BUILD"
  set +e
  "$CMAKE_BIN" -S "$FC_SRC" -B "$FC_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-I$SRC/gl4es-master/include -I$SRC/GLU-master/include" \
    -DCMAKE_CXX_FLAGS="-I$SRC/gl4es-master/include -I$SRC/GLU-master/include" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
    -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM=android-24 \
    -DCMAKE_PREFIX_PATH="$PY_PREFIX;$PREFIX;$QT_ANDROID" \
    -DCMAKE_FIND_ROOT_PATH="$PY_PREFIX;$PREFIX;$QT_ANDROID" \
    -DQt6_DIR="$QT_ANDROID/lib/cmake/Qt6" \
    -DQT_HOST_PATH="$QT_HOST" \
    -DPython3_EXECUTABLE="$HOST_PY" \
    -DPython3_INCLUDE_DIR="$PY_PREFIX/include/python3.11" \
    -DPython3_LIBRARY="$PY_PREFIX/lib/libpython3.11.so" \
    -DPython3_LIBRARIES="$PY_PREFIX/lib/libpython3.11.so" \
    -DPython_EXECUTABLE="$HOST_PY" \
    -DPython_INCLUDE_DIR="$PY_PREFIX/include/python3.11" \
    -DPython_LIBRARY="$PY_PREFIX/lib/libpython3.11.so" \
    -DPython_LIBRARIES="$PY_PREFIX/lib/libpython3.11.so" \
    -DBUILD_DYNAMIC_LINK_PYTHON=ON \
    -DBUILD_GUI=ON \
    -DBUILD_FLAT_MESH=OFF \
    -DBUILD_CAM=OFF \
    -DBUILD_BIM=OFF \
    -DBUILD_FEM=OFF \
    -DBUILD_MESH_PART=OFF \
    -DBUILD_OPENSCAD=OFF \
    -DBUILD_ASSEMBLY=ON \
    -DBUILD_DRAFT=ON \
    -DBUILD_HELP=ON \
    -DBUILD_INSPECTION=ON \
    -DBUILD_MATERIAL=ON \
    -DBUILD_MEASURE=ON \
    -DBUILD_MESH=ON \
    -DBUILD_PART=ON \
    -DBUILD_PLOT=ON \
    -DBUILD_POINTS=ON \
    -DBUILD_ROBOT=ON \
    -DBUILD_SHOW=ON \
    -DBUILD_SKETCHER=ON \
    -DBUILD_SPREADSHEET=ON \
    -DBUILD_START=ON \
    -DBUILD_SURFACE=ON \
    -DBUILD_TECHDRAW=ON \
    -DBUILD_TEST=ON \
    -DBUILD_TUX=ON \
    -DBUILD_WEB=ON \
    -DFREECAD_USE_SHIBOKEN=OFF \
    -DFREECAD_USE_PYSIDE=OFF \
    -DFREECAD_USE_EXTERNAL_SMESH=OFF \
    -DFREECAD_USE_EXTERNAL_PYCXX=OFF \
    -DFREECAD_USE_EXTERNAL_COIN_PIVY=OFF \
    -DFREECAD_USE_EXTERNAL_ZIPIOS=OFF \
    -DFREECAD_USE_EXTERNAL_JSON=OFF \
    -DFREECAD_USE_EXTERNAL_KDL=OFF \
    -DFREECAD_USE_EXTERNAL_KDTREE=OFF \
    -DFREECAD_USE_EXTERNAL_CLIPPER2=OFF \
    -DFREECAD_USE_EXTERNAL_E57FORMAT=OFF \
    -DFREECAD_USE_EXTERNAL_ONDSELSOLVER=OFF \
    -DFREECAD_USE_PCL=OFF \
    -DFREECAD_USE_FREETYPE=ON \
    -DFREECAD_USE_QT_DIALOGS=OFF \
    -DFREECAD_USE_3DCONNEXION_LEGACY=ON \
    -DFREECAD_USE_CCACHE=OFF \
    -DENABLE_DEVELOPER_TESTS=OFF \
    -DFREECAD_RCC_COMPRESSION_ALGO=zlib \
    -DFREECAD_RCC_COMPRESSION_LEVEL=9 \
    -DHAVE_3DS_IMPORT_CAPABILITIES=OFF \
    -DHAVE_SOUND=OFF \
    -DCOIN_BUILD_GLX=OFF \
    -DCOIN_BUILD_EGL=ON \
    -DCOIN_BUILD_SINGLE_LIB=OFF \
    -DCOIN_THREADSAFE=OFF \
    -DCOIN_USE_CPACK=OFF \
    -DCOIN_VERBOSE=OFF \
    -DCOIN_BUILD_DOCUMENTATION=OFF \
    -DCOIN_BUILD_AWESOME_DOCUMENTATION=OFF \
    -DCOIN_BUILD_EXAMPLES=OFF \
    -DCOIN_BUILD_TESTS=OFF \
    -DCOIN_BUILD_LEGACY_GL_RENDERER=ON \
    -DCOIN_HAVE_JAVASCRIPT=ON \
    -DCOIN_DEBUG_CHECK_THREAD=OFF \
    -DCOIN_STRICT_WARNINGS=OFF \
    -DCOIN_INSTALL=OFF \
    > "$WORK/log-fc-configure.txt" 2>&1
  rc=$?
  set -e
  grep -E "Could NOT find|CMake Error|missing|FATAL|Configuring done|Generating done" "$WORK/log-fc-configure.txt" | tail -40 || true
  if [ $rc -ne 0 ]; then log_tail "$WORK/log-fc-configure.txt" 120; exit $rc; fi
  echo "configure OK"
}

fc_build() {
  export LIBRARY_PATH="$PREFIX/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
  echo "== [fc-build] FreeCAD build =="
  set +e
  "$CMAKE_BIN" --build "$FC_BUILD" -j"$JOBS" > "$WORK/log-fc-build.txt" 2>&1
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    echo "BUILD FAILED rc=$rc"
    grep -n -E "error:|FAILED:|fatal error" "$WORK/log-fc-build.txt" | tail -40 || true
    log_tail "$WORK/log-fc-build.txt" 80
    exit $rc
  fi
  echo "build OK"; ls -la "$FC_BUILD/lib"/libFreeCAD*.so "$FC_BUILD/bin/FreeCAD" 2>/dev/null || true
}

# ─────────────────────────────────────────────────────────────────────────────
case "$STAGE" in
  deps) deps ;;
  gl4es-coin) gl4es_coin ;;
  python) python_stage ;;
  fc-src) fc_src ;;
  fc-config) fc_config ;;
  fc-build) fc_build ;;
  stage) python3 "$REPO_ROOT/scripts/linux-stage-apk.py" ;;
  apk) bash "$REPO_ROOT/scripts/linux-apk.sh" ;;
  *) echo "unknown stage $STAGE"; exit 2 ;;
esac
