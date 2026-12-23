#!/usr/bin/env python3
"""libc++ compatibility sweep for FreeCAD sources on the Android NDK.

libc++ (NDK) instantiates std::unique_ptr<Ui_*>::~unique_ptr() eagerly, so a class holding
`std::unique_ptr<Ui_*> ui` with only a forward-declared Ui type fails to compile in TUs that
don't include the generated ui_*.h.  Fix: ensure every such class declares its destructor in
the header, and define it out-of-line in the matching .cpp (which already includes ui_*.h)
at top-level scope, qualified with the class's real namespace.

Idempotent and deterministic: never adds any #include, never guesses namespaces from
`using namespace`, only defines destructors at EOF where brace depth is 0.
Usage: fc-libcxx-sweep.py <FreeCAD/src>
"""
import os
import re
import sys

DTOR_DEFAULT_RE = re.compile(
    r"(?m)^([ \t]*)((?:virtual\s+)?)~(\w+)\(\)\s*(override\s*)?=\s*default\s*;"
)
# Handles export macros between `class` and the class name: `class GuiExport Foo : public Bar`.
CLASS_RE = re.compile(
    r"(?m)^[ \t]*(?:class|struct)[ \t]+"
    r"(?:[A-Za-z_]\w*(?:\s*\([^)]*\))?[ \t]+(?!(?:final|override)\b))*"
    r"([A-Za-z_]\w*)[^\n;{}]*\n?[ \t]*\{"
)
MEMBER_RE = re.compile(r"std::unique_ptr<\s*(?:Ui_\w+|Ui::\w+)\s*>")


def strip_noise(text):
    """Replace comments and string/char literals with spaces (same length)."""
    out = list(text)
    i, n, state = 0, len(text), None
    while i < n:
        c = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if state == "line":
            if c == "\n":
                state = None
            else:
                out[i] = " "
        elif state == "block":
            out[i] = " "
            if c == "*" and nxt == "/":
                out[i + 1] = " "
                state = None
                i += 1
        elif state in ('"', "'"):
            out[i] = " "
            if c == "\\":
                if i + 1 < n:
                    out[i + 1] = " "
                i += 1
            elif c == state:
                state = None
        else:
            if c == "/" and nxt == "/":
                state = "line"
                out[i] = " "
            elif c == "/" and nxt == "*":
                state = "block"
                out[i] = " "
            elif c in ('"', "'"):
                state = c
                out[i] = " "
        i += 1
    return "".join(out)


def brace_depth(clean):
    return clean.count("{") - clean.count("}")


def matching_brace(clean, open_pos):
    depth = 0
    for i in range(open_pos, len(clean)):
        if clean[i] == "{":
            depth += 1
        elif clean[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return -1


def namespace_stack_at(clean, pos):
    stack = []
    for m in re.finditer(r"\bnamespace\b|\{|\}", clean[:pos]):
        tok = m.group(0)
        if tok == "{":
            prefix = clean[max(0, m.start() - 120):m.start()]
            nm = re.search(r"\bnamespace\s+([\w:]+)\s*$", prefix)
            stack.append(nm.group(1) if nm else None)
        elif tok == "}":
            if stack:
                stack.pop()
    return [s for s in stack if s]


def enclosing_class(clean, pos):
    """Innermost class/struct whose brace body actually contains pos (nested classes aware)."""
    best = None
    for m in CLASS_RE.finditer(clean[:pos]):
        open_pos = m.end() - 1
        close_pos = matching_brace(clean, open_pos)
        if close_pos < 0 or close_pos <= pos:
            continue
        best = (m.start(), m.group(1), open_pos)  # later (inner) definition wins
    return best


def all_classes(clean):
    return [(m.start(), m.group(1), m.end() - 1) for m in CLASS_RE.finditer(clean)]


def process_file(hp, cpp):
    hsrc = open(hp, encoding="utf-8", errors="ignore").read()
    csrc = open(cpp, encoding="utf-8", errors="ignore").read()
    hclean = strip_noise(hsrc)
    handled = set()

    # 1) defaulted destructors -> declaration (keep virtual/override)
    def repl_dtor(m):
        indent, virt, cls, ovr = m.group(1), m.group(2), m.group(3), m.group(4)
        handled.add(cls)
        if ovr:
            return f"{indent}{virt}~{cls}() {ovr.strip()};"
        return f"{indent}{virt}~{cls}();"

    new_h = DTOR_DEFAULT_RE.sub(repl_dtor, hsrc)
    if new_h != hsrc:
        hsrc = new_h
        hclean = strip_noise(hsrc)

    # 2) classes holding unique_ptr<Ui...> with no destructor declared -> insert declaration
    inserts = []  # (offset, text, cls)
    seen_class_starts = set()
    for mm in MEMBER_RE.finditer(hclean):
        info = enclosing_class(hclean, mm.start())
        if not info:
            continue
        cstart, cls, open_pos = info
        if cstart in seen_class_starts:
            continue
        seen_class_starts.add(cstart)
        close_pos = matching_brace(hclean, open_pos)
        if close_pos < 0:
            continue
        body = hclean[open_pos:close_pos]
        if re.search(r"~\s*" + re.escape(cls) + r"\s*\(", body):
            continue
        mem_rel = mm.start() - open_pos
        pub = re.search(r"(?m)^[ \t]*public[ \t]*:[ \t]*\r?\n", body[:mem_rel])
        if pub:
            insp = open_pos + pub.end()
            inserts.append((insp, "    ~" + cls + "();\n", cls))
        else:
            insp = open_pos + 1
            inserts.append((insp, "\npublic:\n    ~" + cls + "();\n", cls))
        handled.add(cls)
    for insp, text, cls in sorted(inserts, key=lambda t: -t[0]):
        hsrc = hsrc[:insp] + text + hsrc[insp:]

    if not handled:
        return None

    hclean = strip_noise(hsrc)
    cclean = strip_noise(csrc)
    if brace_depth(cclean) != 0:
        return ("SKIP", "cpp brace depth != 0 at EOF")

    # namespace of the class = namespace nesting at the member declaration
    first_cls = sorted(handled)[0]
    cls_pos = -1
    for m in re.finditer(r"(?m)^[ \t]*(?:class|struct)[ \t]+" + re.escape(first_cls) + r"\b", hclean):
        cls_pos = m.start()
    if cls_pos < 0:
        # class name from a defaulted dtor not matching class regex; locate member
        mm0 = MEMBER_RE.search(hclean)
        if mm0:
            info = enclosing_class(hclean, mm0.start())
            if info:
                cls_pos = info[0]
    ns = namespace_stack_at(hclean, cls_pos) if cls_pos >= 0 else []
    qual = ("::".join(ns) + "::") if ns else ""

    defs = []
    for cls in sorted(handled):
        pat = r"(?m)^[ \t]*" + re.escape(qual + cls) + r"::~" + re.escape(cls) + r"\s*\("
        if re.search(pat, csrc):
            continue
        defs.append(f"{qual}{cls}::~{cls}() = default;\n")
    if not defs:
        return None
    if not csrc.endswith("\n"):
        csrc += "\n"
    csrc += "\n" + "".join(defs)
    open(hp, "w", encoding="utf-8").write(hsrc)
    open(cpp, "w", encoding="utf-8").write(csrc)
    return ("OK", sorted(handled), ns)


def main():
    root = sys.argv[1]
    patched = []
    skipped = []
    for dirpath, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if d not in (".git", "3rdParty")]
        for fn in sorted(files):
            if not fn.endswith(".h"):
                continue
            hp = os.path.join(dirpath, fn)
            try:
                hsrc = open(hp, encoding="utf-8", errors="ignore").read()
            except Exception:
                continue
            if "std::unique_ptr<Ui_" not in hsrc and "std::unique_ptr<Ui::" not in hsrc:
                continue
            if re.search(r'#\s*include\s*[<"]ui_', hsrc):
                # header already pulls the generated ui header: Ui type is complete
                continue
            cpp = os.path.join(dirpath, fn[:-2] + ".cpp")
            if not os.path.isfile(cpp):
                skipped.append((fn, "no cpp"))
                continue
            csrc = open(cpp, encoding="utf-8", errors="ignore").read()
            if not re.search(r'#\s*include\s*[<"]ui_', csrc):
                skipped.append((fn, "cpp has no ui_ include"))
                continue
            res = process_file(hp, cpp)
            if not res:
                continue
            if res[0] == "SKIP":
                skipped.append((fn, res[1]))
                continue
            patched.append((os.path.relpath(hp, root), res[1], res[2]))
    for hp, clss, ns in patched:
        print("patched %s: %s (ns=%s)" % (hp, clss, ns))
    for fn, why in skipped:
        print("SKIPPED %s: %s" % (fn, why))
    print("headers patched for libc++ incomplete Ui unique_ptr:", len(patched))


if __name__ == "__main__":
    main()
