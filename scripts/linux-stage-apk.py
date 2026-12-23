#!/usr/bin/env python3
"""Stage a FreeCAD Android GUI build into android-app (jniLibs / assets / res).

Adapted from the Mac port's ad-hoc assembly steps documented in STATUS.md:
  * jniLibs: prefix libs, FreeCAD libs, Qt Android libs (NEEDED closure), Qt plugins
  * entry shim libFreeCAD_arm64-v8a.so built from bin/FreeCAD's two Main objects recompiled -fPIC
  * assets/pylib (CPython 3.11 stdlib + PySide6/shiboken6 6.8.3 Android wheels + Ext packages)
  * assets/Mod, assets/share, modmap.txt, res/values/libs.xml
"""
import os, re, sys, shutil, glob, json, zipfile, subprocess, urllib.request, pathlib

WORK = os.environ["WORK"]
PREFIX = os.environ["PREFIX"]
PY_PREFIX = os.environ["PY_PREFIX"]
QT_ANDROID = os.environ["QT_ANDROID"]
NDK = os.environ["NDK"]
BIN = os.environ["BIN"]
SYSROOT = os.environ["SYSROOT"]
FC_BUILD = os.environ["FC_BUILD"]
FC_SRC = os.environ["FC_SRC"]
FC_INSTALL = os.environ["FC_INSTALL"]
FREECAD_REF = os.environ.get("FREECAD_REF", "26.3")
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
APP = os.path.join(REPO_ROOT, "android-app")
JNI = os.path.join(APP, "jniLibs", "arm64-v8a")
ASSETS = os.path.join(APP, "app", "src", "main", "assets")
RES_VALUES = os.path.join(APP, "app", "src", "main", "res", "values")
SHIM_DIR = os.path.join(WORK, "shim")

READELF = os.path.join(BIN, "llvm-readelf")
STRIP = os.path.join(BIN, "llvm-strip")
OBJCOPY = os.path.join(BIN, "llvm-objcopy")
NINJA = shutil.which("ninja") or "ninja"
CMAKE = shutil.which("cmake") or "cmake"

SYSTEM_LIBS = {
    "libc.so", "libm.so", "libdl.so", "liblog.so", "libandroid.so", "libEGL.so",
    "libGLESv2.so", "libGLESv3.so", "libz.so", "libjnigraphics.so", "libOpenSLES.so",
    "libcamera2ndk.so", "libmediandk.so", "libvulkan.so", "libnativewindow.so",
    "libsync.so", "libaaudio.so", "libamidi.so", "libneuralnetworks.so",
    "libc++.so", "libstdc++.so", "libhwui.so", "libui.so", "libgui.so",
    "libutils.so", "libcutils.so", "libhardware.so", "libinput.so", "librs.so",
    "libandroid_runtime.so", "libbinder.so", "libft2.so", "libpng.so",
    "libexpat.so", "libportable.so", "libfmq.so", "libgrallocusage.so",
    "libcgrouprc.so", "libprocessgroup.so", "libhidlbase.so", "libbase.so",
    "liblzma.so", "libziparchive.so", "libdemangle.so", "libunwindstack.so",
}

def log(msg):
    print(msg, flush=True)

def run(cmd, cwd=None, logfile=None, check=True, env=None):
    p = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors="replace", env=env)
    if logfile:
        with open(logfile, "w") as f:
            f.write(p.stdout)
    if check and p.returncode != 0:
        log("CMD FAILED rc=%d: %s" % (p.returncode, " ".join(cmd[:8])))
        for line in p.stdout.splitlines()[-60:]:
            log("  " + line)
        raise SystemExit(p.returncode)
    return p

def needed_libs(path):
    p = subprocess.run([READELF, "-d", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace")
    out = []
    for line in p.stdout.splitlines():
        m = re.search(r"\(NEEDED\)\s+Shared library: \[(.+?)\]", line)
        if m:
            out.append(m.group(1))
    return out

def is_arm64(path):
    p = subprocess.run([READELF, "-h", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace")
    return "AArch64" in p.stdout

def soname(path):
    p = subprocess.run([READELF, "-d", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, errors="replace")
    m = re.search(r"\(SONAME\)\s+Library soname: \[(.+?)\]", p.stdout)
    return m.group(1) if m else None

# ── 1. install tree ─────────────────────────────────────────────────────────
if os.path.isdir(FC_INSTALL):
    shutil.rmtree(FC_INSTALL, ignore_errors=True)
os.makedirs(FC_INSTALL, exist_ok=True)
log("== cmake --install %s -> %s ==" % (FC_BUILD, FC_INSTALL))
p = run([CMAKE, "--install", FC_BUILD, "--prefix", FC_INSTALL], logfile=os.path.join(WORK, "log-fc-install.txt"), check=False)
if p.returncode != 0:
    log("WARNING: cmake --install returned %d; tail:" % p.returncode)
    for line in p.stdout.splitlines()[-30:]:
        log("  " + line)

# ── 2. entry shim libFreeCAD_arm64-v8a.so ───────────────────────────────────
def compiler_argv(cmdline):
    import shlex
    raw = shlex.split(cmdline)
    start = 0
    for i, tok in enumerate(raw):
        b = os.path.basename(tok)
        if b.startswith("clang++") or b in ("c++", "clang") or "/clang++" in tok:
            start = i
            break
    argv = []
    for tok in raw[start:]:
        if tok == "&&":
            break
        argv.append(tok)
    return argv

def build_entry_shim():
    freecad_bin = os.path.join(FC_BUILD, "bin", "FreeCAD")
    if not os.path.isfile(freecad_bin):
        log("ERROR: %s missing; cannot build entry shim" % freecad_bin)
        raise SystemExit(1)
    os.makedirs(SHIM_DIR, exist_ok=True)
    cmds = run([NINJA, "-C", FC_BUILD, "-t", "commands"]).stdout.splitlines()
    link_line = None
    for line in cmds:
        if re.search(r"(^|\s)-o\s+\S*bin/FreeCAD(\s|$)", line):
            link_line = line
    if not link_line:
        log("ERROR: bin/FreeCAD link command not found in ninja commands")
        raise SystemExit(1)
    import shlex
    toks = compiler_argv(link_line)
    # output
    out_idx = toks.index("-o")
    objs = [t for t in toks if t.endswith(".o")]
    main_objs = [o for o in objs if ("src/Main/" in o or "FreeCADMain" in o or "MainGui" in o)]
    log("entry shim: %d objs, main objs: %s" % (len(objs), main_objs))
    if not main_objs:
        main_objs = objs[:]
    rebuilt = []
    for obj in main_objs:
        comp = None
        for line in cmds:
            if re.search(r"(^|\s)-o\s+" + re.escape(obj) + r"(\s|$)", line):
                comp = line
                break
        if not comp:
            log("ERROR: compile command for %s not found" % obj)
            raise SystemExit(1)
        ct = compiler_argv(comp)
        new_obj = os.path.join(SHIM_DIR, os.path.basename(obj))
        if "-o" in ct:
            ci = ct.index("-o")
            ct[ci + 1] = new_obj
        ct = [x for x in ct if x not in ("-fPIE", "-fpie", "-fPIC", "-fpic", "-pie")]
        ct.append("-fPIC")
        run(ct, cwd=FC_BUILD, logfile=os.path.join(WORK, "log-shim-compile.txt"))
        run([OBJCOPY, "--redefine-sym", "main=freecad_gui_main", new_obj], check=True)
        rebuilt.append(new_obj)
    lt = []
    skip_next = False
    for i, t in enumerate(toks):
        if skip_next:
            skip_next = False
            continue
        if t == "-o":
            lt.append("-o"); lt.append(os.path.join(JNI, "libFreeCAD_arm64-v8a.so")); skip_next = True
            lt.extend(rebuilt)  # rebuilt PIC objects must precede the libraries
        elif t in main_objs:
            continue
        elif t in ("-pie", "-Wl,-pie", "-no-pie", "-Wl,-no-pie"):
            continue
        else:
            lt.append(t)
    if not lt or "clang" not in os.path.basename(lt[0]):
        raise SystemExit("ERROR: unexpected link argv head: %r" % (lt[:5],))
    lt.extend(rebuilt) if False else None
    extra_flags = []
    if "-shared" not in lt:
        extra_flags.append("-shared")
    extra_flags.extend(["-fPIC", "-Wl,-soname,libFreeCAD_arm64-v8a.so", "-Wl,-z,max-page-size=16384"])
    lt[1:1] = extra_flags
    run(lt, cwd=FC_BUILD, logfile=os.path.join(WORK, "log-shim-link.txt"))
    out = os.path.join(JNI, "libFreeCAD_arm64-v8a.so")
    if not os.path.isfile(out):
        log("ERROR: entry shim link produced no output")
        raise SystemExit(1)
    log("entry shim built: %d bytes (compiled %d main objects)" % (os.path.getsize(out), len(rebuilt)))

# ── 3. jniLibs ──────────────────────────────────────────────────────────────
os.makedirs(JNI, exist_ok=True)
for f in glob.glob(os.path.join(JNI, "*")):
    os.remove(f) if os.path.isfile(f) else shutil.rmtree(f, ignore_errors=True)

def copy_lib(src, name, seen_names=None):
    dst = os.path.join(JNI, name)
    if os.path.exists(dst):
        return False
    shutil.copy2(os.path.realpath(src), dst)
    return True

log("== staging prefix libs ==")
n_prefix = 0
for path in sorted(glob.glob(os.path.join(PREFIX, "lib", "*.so*"))):
    base = os.path.basename(path)
    if not base.startswith("lib"):
        continue
    real = os.path.realpath(path)
    if not os.path.isfile(real):
        continue
    is_elf = is_arm64(real)
    if not is_elf:
        continue
    # unversioned alias name (libFoo.so) and SONAME if different
    names = set()
    if base.endswith(".so"):
        names.add(base)
    sn = soname(real)
    if sn:
        names.add(sn)
    if not names:
        names.add(base)
    for nm in names:
        if not nm.endswith(".so") and "." not in nm:
            nm = nm + ".so"
        if copy_lib(real, nm):
            n_prefix += 1
log("prefix libs staged: %d" % n_prefix)
for pyso in sorted(glob.glob(os.path.join(PY_PREFIX, "lib", "libpython3.11.so*"))):
    if os.path.isfile(pyso):
        shutil.copy2(os.path.realpath(pyso), os.path.join(JNI, "libpython3.11.so"))
        log("staged libpython3.11.so <- %s" % pyso)
        break

log("== staging FreeCAD build/install libs ==")
fc_roots = []
for d in (os.path.join(FC_BUILD, "lib"), os.path.join(FC_BUILD, "Mod"), os.path.join(FC_BUILD, "Ext"),
          os.path.join(FC_INSTALL, "lib"), os.path.join(FC_INSTALL, "Mod"), os.path.join(FC_INSTALL, "Ext"),
          FC_INSTALL):
    if os.path.isdir(d):
        fc_roots.append(d)
n_fc = 0
copied_names = set()
for root in fc_roots:
    for path in sorted(glob.glob(os.path.join(root, "**", "*.so*"), recursive=True)):
        if not os.path.isfile(path):
            continue
        base = os.path.basename(path)
        if base.startswith("libplugins_") or base in copied_names:
            continue
        if not is_arm64(path):
            continue
        # skip third-party duplicates already in prefix
        if os.path.exists(os.path.join(JNI, base)) or os.path.exists(os.path.join(PREFIX, "lib", base)):
            continue
        shutil.copy2(os.path.realpath(path), os.path.join(JNI, base))
        copied_names.add(base)
        n_fc += 1
log("FreeCAD libs staged: %d" % n_fc)

log("== staging Qt plugins + Qt6Android.jar ==")
qt_plugin_globs = [
    "platforms/*.so", "styles/*.so",
    "imageformats/*qsvg*.so", "imageformats/*qgif*.so", "imageformats/*qico*.so", "imageformats/*qjpeg*.so",
    "iconengines/*qsvgicon*.so",
    "platforminputcontexts/*.so",
]
n_plug = 0
for g in qt_plugin_globs:
    for path in sorted(glob.glob(os.path.join(QT_ANDROID, "plugins", g))):
        base = os.path.basename(path)
        if not os.path.exists(os.path.join(JNI, base)):
            shutil.copy2(path, os.path.join(JNI, base)); n_plug += 1
log("Qt plugins staged: %d" % n_plug)
for pth in sorted(glob.glob(os.path.join(QT_ANDROID, "plugins", "platforms", "*qtforandroid*.so"))):
    canon = os.path.join(JNI, "libplugins_platforms_qtforandroid_arm64-v8a.so")
    if not os.path.exists(canon):
        shutil.copy2(pth, canon)
        log("canonical qtforandroid plugin copied from %s" % os.path.basename(pth))
log("platform plugin files in JNI: %s" % sorted(os.path.basename(x) for x in glob.glob(os.path.join(JNI, "*platform*qtforandroid*.so"))))
for cand in glob.glob(os.path.join(QT_ANDROID, "**", "Qt6Android.jar"), recursive=True):
    shutil.copy2(cand, os.path.join(APP, "app", "libs", "Qt6Android.jar"))
    log("Qt6Android.jar <- %s (%d bytes)" % (cand, os.path.getsize(cand)))
    break

build_entry_shim()

log("== NEEDED closure ==")
lib_dirs = [os.path.join(QT_ANDROID, "lib"), os.path.join(PREFIX, "lib"), os.path.join(PY_PREFIX, "lib"),
            os.path.join(SYSROOT, "usr", "lib", "aarch64-linux-android"),
            os.path.join(FC_BUILD, "lib"), os.path.join(FC_INSTALL, "lib")]
changed = True
iters = 0
while changed and iters < 12:
    changed = False; iters += 1
    for path in list(glob.glob(os.path.join(JNI, "*.so"))):
        for nm in needed_libs(path):
            if nm in SYSTEM_LIBS or os.path.exists(os.path.join(JNI, nm)):
                continue
            found = None
            for d in lib_dirs:
                c = os.path.join(d, nm)
                if os.path.isfile(c):
                    found = c; break
            if not found:
                # Qt libs sometimes lose the _arm64-v8a suffix in NEEDED or vice versa
                m = re.match(r"^lib(Qt6[A-Za-z0-9]+)(_arm64-v8a)?\.so$", nm)
                if m:
                    alt = os.path.join(QT_ANDROID, "lib", "lib%s_arm64-v8a.so" % m.group(1))
                    if os.path.isfile(alt):
                        found = alt
                elif nm == "libc++_shared.so":
                    alt = os.path.join(SYSROOT, "usr", "lib", "aarch64-linux-android", "libc++_shared.so")
                    if os.path.isfile(alt):
                        found = alt
            if found:
                shutil.copy2(os.path.realpath(found), os.path.join(JNI, nm))
                log("  closure: +%s" % nm)
                changed = True
            else:
                log("  closure: UNRESOLVED %s (needed by %s)" % (nm, os.path.basename(path)))
if not os.path.exists(os.path.join(JNI, "libc++_shared.so")):
    cxxso = os.path.join(SYSROOT, "usr", "lib", "aarch64-linux-android", "libc++_shared.so")
    if os.path.isfile(cxxso):
        shutil.copy2(cxxso, os.path.join(JNI, "libc++_shared.so"))
        log("staged libc++_shared.so from NDK sysroot")
log("jniLibs count: %d" % len(glob.glob(os.path.join(JNI, "*.so"))))

log("== stripping jniLibs ==")
for path in glob.glob(os.path.join(JNI, "*.so")):
    if os.path.basename(path) == "libFreeCAD_arm64-v8a.so":
        continue  # keep entry shim unstripped for symbol check
    subprocess.run([STRIP, "--strip-unneeded", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# ── 4. assets ───────────────────────────────────────────────────────────────
log("== staging assets ==")
# preserve scripts dir
scripts_tmp = os.path.join(WORK, "assets-scripts-backup")
shutil.rmtree(scripts_tmp, ignore_errors=True)
if os.path.isdir(os.path.join(ASSETS, "scripts")):
    shutil.copytree(os.path.join(ASSETS, "scripts"), scripts_tmp)
old_modmap = os.path.join(ASSETS, "modmap.txt")
old_modmap_lines = []
if os.path.isfile(old_modmap):
    old_modmap_lines = [l.strip() for l in open(old_modmap) if l.strip() and not l.startswith("#")]
for entry in os.listdir(ASSETS):
    p = os.path.join(ASSETS, entry)
    if os.path.isdir(p):
        shutil.rmtree(p)
    else:
        os.remove(p)

# pylib
py_stdlib = os.path.join(PY_PREFIX, "lib", "python3.11")
pylib_dst = os.path.join(ASSETS, "pylib", "lib")
os.makedirs(pylib_dst, exist_ok=True)
shutil.copytree(py_stdlib, os.path.join(pylib_dst, "python3.11"))
site_packages = os.path.join(pylib_dst, "python3.11", "site-packages")
os.makedirs(site_packages, exist_ok=True)
log("pylib stdlib copied: %d files" % sum(len(fs) for _, _, fs in os.walk(pylib_dst)))

# wheels
wheels_dir = os.path.join(WORK, "wheels"); os.makedirs(wheels_dir, exist_ok=True)
base_url = "https://download.qt.io/official_releases/QtForPython"
for pkg, folder in (("PySide6", "pyside6"), ("shiboken6", "shiboken6")):
    whl = os.path.join(wheels_dir, "%s-6.8.3-6.8.3-cp311-cp311-android_aarch64.whl" % pkg)
    if not os.path.isfile(whl) or os.path.getsize(whl) < 100000:
        url = "%s/%s/%s-6.8.3-6.8.3-cp311-cp311-android_aarch64.whl" % (base_url, folder, pkg)
        log("downloading %s" % url)
        for attempt in range(4):
            try:
                urllib.request.urlretrieve(url, whl); break
            except Exception as e:
                log("  retry %d: %s" % (attempt, e))
        else:
            raise SystemExit("failed to download " + url)
    with zipfile.ZipFile(whl) as z:
        z.extractall(site_packages)
    log("extracted %s (%d bytes)" % (pkg, os.path.getsize(whl)))

# Ext packages from build/install
ext_found = {}
for root in (os.path.join(FC_BUILD, "Ext"), os.path.join(FC_INSTALL, "Ext"),
             os.path.join(FC_INSTALL, "lib", "Ext"), os.path.join(FC_INSTALL, "share", "Ext"),
             os.path.join(FC_BUILD, "src", "Ext"), os.path.join(FC_SRC, "src", "Ext")):
    if not os.path.isdir(root):
        continue
    for name in ("freecad", "PySide", "lazy_loader"):
        cand = os.path.join(root, name)
        if os.path.isdir(cand) and name not in ext_found:
            ext_found[name] = cand
for name, cand in ext_found.items():
    shutil.copytree(cand, os.path.join(site_packages, name), dirs_exist_ok=True)
    log("Ext: %s <- %s" % (name, cand))
if len(ext_found) < 3:
    log("NOTE: Ext dirs found only: %s" % sorted(ext_found))
# defusedxml (small pure-python, optional)
try:
    dx = os.path.join(wheels_dir, "defusedxml.zip")
    if not os.path.isfile(dx):
        urllib.request.urlretrieve("https://github.com/tiran/defusedxml/archive/refs/tags/v0.7.1.zip", dx)
    with zipfile.ZipFile(dx) as z:
        for n in z.namelist():
            if n.startswith("defusedxml-0.7.1/defusedxml/") and n.endswith(".py"):
                rel = n.split("defusedxml-0.7.1/", 1)[1]
                dest = os.path.join(site_packages, rel)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as f: f.write(z.read(n))
    log("defusedxml copied")
except Exception as e:
    log("defusedxml skipped: %s" % e)

# Mod
mod_dst = os.path.join(ASSETS, "Mod"); os.makedirs(mod_dst, exist_ok=True)
mod_src = None
for cand in (os.path.join(FC_INSTALL, "share", "Mod"), os.path.join(FC_INSTALL, "Mod"),
             os.path.join(FC_BUILD, "Mod"), os.path.join(FC_INSTALL, "share", "freecad", "Mod")):
    if os.path.isdir(cand):
        mod_src = cand; break
if mod_src:
    for d in sorted(os.listdir(mod_src)):
        s = os.path.join(mod_src, d)
        if os.path.isdir(s):
            shutil.copytree(s, os.path.join(mod_dst, d), ignore=shutil.ignore_patterns("*.so", "*.a", "*.o"), dirs_exist_ok=True)
        elif os.path.isfile(s):
            shutil.copy2(s, os.path.join(mod_dst, d))
    log("Mod from install tree: %s" % mod_src)
else:
    # fallback: source tree python assets
    src_mod = os.path.join(FC_SRC, "src", "Mod")
    KEEP = (".py", ".ui", ".qrc", ".json", ".xml", ".txt", ".cfg", ".svg", ".png", ".jpg", ".jpeg",
            ".csv", ".md", ".fcmacro", ".pyi", ".fcstd", ".ttf", ".otf", ".ico")
    for wb in sorted(os.listdir(src_mod)):
        s = os.path.join(src_mod, wb)
        if not os.path.isdir(s):
            continue
        for root, dirs, files in os.walk(s):
            dirs[:] = [d for d in dirs if d not in ("CMakeFiles", "test", "Test", "tests", "Tests")]
            for fn in files:
                if not fn.endswith(KEEP) or fn == "CMakeLists.txt":
                    continue
                rel = os.path.relpath(os.path.join(root, fn), src_mod)
                dst = os.path.join(mod_dst, rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copy2(os.path.join(root, fn), dst)
    log("Mod from source tree (filtered)")
# pivy python package
if not os.path.isdir(os.path.join(mod_dst, "pivy")):
    piv = os.path.join(FC_SRC, "src", "3rdParty", "pivy", "pivy")
    if os.path.isdir(piv):
        shutil.copytree(piv, os.path.join(mod_dst, "pivy"), ignore=shutil.ignore_patterns("*.so", "*.cpp", "*.h"))
        log("pivy python package copied from 3rdParty")

# share
share_dst = os.path.join(ASSETS, "share"); os.makedirs(share_dst, exist_ok=True)
share_src = None
for cand in (os.path.join(FC_INSTALL, "share"), os.path.join(FC_BUILD, "share")):
    if os.path.isdir(cand):
        share_src = cand; break
if share_src:
    for d in os.listdir(share_src):
        if d in ("Mod", "Ext"):
            continue
        s = os.path.join(share_src, d)
        if os.path.isdir(s):
            shutil.copytree(s, os.path.join(share_dst, d), dirs_exist_ok=True)
        else:
            shutil.copy2(s, os.path.join(share_dst, d))
    log("share from %s" % share_src)
else:
    log("WARNING: no install share dir found")

# scripts
if os.path.isdir(scripts_tmp):
    shutil.copytree(scripts_tmp, os.path.join(ASSETS, "scripts"), dirs_exist_ok=True)
else:
    os.makedirs(os.path.join(ASSETS, "scripts"), exist_ok=True)

# modmap.txt
jni_names = set(os.path.basename(p) for p in glob.glob(os.path.join(JNI, "*.so")))
lines = []
seen = set()
for l in old_modmap_lines:
    parts = l.split("\t")
    if len(parts) == 2 and parts[1] in jni_names:
        lines.append((parts[0], parts[1])); seen.add((parts[0], parts[1]))
for wb in sorted(os.listdir(mod_dst)):
    if not os.path.isdir(os.path.join(mod_dst, wb)):
        continue
    cands = []
    for nm in jni_names:
        if nm.startswith("lib") and nm in ("libFreeCADBase.so", "libFreeCADApp.so", "libFreeCADGui.so"):
            continue
        if nm in (wb + ".so", wb + "App.so", wb + "Gui.so", "_" + wb + ".so", "_" + wb + "App.so", "_" + wb + "Gui.so"):
            cands.append(nm)
    for nm in sorted(cands):
        if (wb, nm) not in seen:
            lines.append((wb, nm)); seen.add((wb, nm))
with open(os.path.join(ASSETS, "modmap.txt"), "w") as f:
    for wb, nm in lines:
        f.write("%s\t%s\n" % (wb, nm))
log("modmap entries: %d" % len(lines))

# MainActivity PY_ASSETS_VERSION bump
ma = os.path.join(APP, "app", "src", "main", "java", "org", "freecad", "android", "MainActivity.java")
if os.path.isfile(ma):
    src = open(ma).read()
    new = re.sub(r'PY_ASSETS_VERSION\s*=\s*"(\d+)"', lambda m: 'PY_ASSETS_VERSION = "%d"' % (int(m.group(1)) + 1), src, count=1)
    if new != src:
        open(ma, "w").write(new)
        log("MainActivity PY_ASSETS_VERSION bumped")

# ── 5. libs.xml ─────────────────────────────────────────────────────────────
qt_libs = []
bundled = []
all_libs = sorted(jni_names)
def bare(n):
    return n[3:-3] if n.startswith("lib") and n.endswith(".so") else n
for n in all_libs:
    if n.startswith("libQt6") or n.startswith("libplugins_"):
        qt_libs.append(bare(n))
for first in ("python3.11", "c++_shared"):
    fn = "lib%s.so" % first
    if fn in jni_names:
        bundled.append(first)
for n in all_libs:
    if not n.startswith("lib") or not n.endswith(".so"):
        continue
    if n.startswith("libQt6") or n.startswith("libplugins_"):
        continue
    b = bare(n)
    if b in bundled:
        continue
    bundled.append(b)
libs_xml = ['<?xml version="1.0" encoding="utf-8"?>', "<resources>", '    <array name="qt_libs">']
for b in qt_libs:
    libs_xml.append("        <item>arm64-v8a;%s</item>" % b)
libs_xml.append("    </array>")
libs_xml.append('    <array name="bundled_libs">')
for b in bundled:
    libs_xml.append("        <item>arm64-v8a;%s</item>" % b)
libs_xml += ["    </array>", '    <array name="load_local_libs">', "    </array>",
             '    <string name="static_init_classes"></string>',
             '    <string name="use_local_qt_libs">1</string>',
             '    <string name="bundle_local_qt_libs">1</string>',
             '    <string name="system_libs_prefix"></string>', "</resources>", ""]
open(os.path.join(RES_VALUES, "libs.xml"), "w").write("\n".join(libs_xml))
log("libs.xml: qt_libs=%d bundled_libs=%d" % (len(qt_libs), len(bundled)))

# summary
def du(path):
    return sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(path) for f in fs if os.path.isfile(os.path.join(r, f)))
log("== STAGE SUMMARY ==")
log("jniLibs: %d .so, %.1f MB" % (len(glob.glob(os.path.join(JNI, "*.so"))), du(JNI)/1e6))
log("assets: %.1f MB (Mod=%d files, share=%d files)" % (
    du(ASSETS)/1e6,
    sum(len(fs) for _, _, fs in os.walk(os.path.join(ASSETS, "Mod"))),
    sum(len(fs) for _, _, fs in os.walk(os.path.join(ASSETS, "share")))))
for must in ("libFreeCADGui.so", "libFreeCADBase.so", "libFreeCADApp.so", "libpython3.11.so",
             "libCoin.so", "libGL.so", "libGLU.so", "libTKernel.so", "libFreeCAD_arm64-v8a.so"):
    log("  %-28s %s" % (must, "OK" if os.path.exists(os.path.join(JNI, must)) else "MISSING"))
for must in ("libQt6Core_arm64-v8a.so", "libQt6Gui_arm64-v8a.so", "libQt6Widgets_arm64-v8a.so"):
    log("  %-28s %s" % (must, "OK" if os.path.exists(os.path.join(JNI, must)) else "MISSING"))
