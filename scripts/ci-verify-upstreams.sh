#!/usr/bin/env bash
# Verify FreeCAD-family port patches against a checked-out upstream tree.
# Usage: ci-verify-upstreams.sh <kind: freecad|coin|gl4es> <checkout_dir> <ref_label> <out_md>
set -uo pipefail

KIND="${1:?kind}"; SRC="${2:?src dir}"; REF="${3:?ref label}"; OUT="${4:?out md}"
PORT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$SRC"
SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
{
  echo "### 目标仓库与引用：\`$REF\`（\`$SRC\`）"
  echo ""
  echo "- 解析到 commit：\`$SHA\`"
} > "$OUT"

check_one() { # patch rel_label strip
  local p="$1" label="$2" strip="$3"
  if git apply -p"$strip" --check "$p" 2>/tmp/apply.err; then
    echo "| \`$label\` | ✅ 干净适用 |" >> "$OUT"
    return 0
  else
    echo "| \`$label\` | ❌ 不适用：\`$(head -2 /tmp/apply.err | tr '\n' ' ' | tr -d '|')\` |" >> "$OUT"
    return 1
  fi
}

case "$KIND" in
  freecad)
    echo "" >> "$OUT"
    echo "| FreeCAD 补丁（单独在原始树上 --check） | 结果 |" >> "$OUT"
    echo "|---|---|" >> "$OUT"
    check_one "$PORT/patches/freecad-gui/04-saf-file-dialog.patch" "freecad-gui/04-saf-file-dialog.patch" 1 || true
    check_one "$PORT/patches/freecad-gui/05-android-start-page.patch" "freecad-gui/05-android-start-page.patch" 1 || true
    check_one "$PORT/patches/freecad-gui/ALL-freecad-gui-android.patch" "freecad-gui/ALL-freecad-gui-android.patch (合集)" 1 || true

    # Sequential chain 04 -> 05 on actual tree copy via git apply --cached? Use temp index to not dirty checkout
    export GIT_INDEX_FILE="$(mktemp /tmp/fc-index-XXXXXX)"
    git read-tree HEAD
    ok_chain=1
    for p in 04-saf-file-dialog.patch 05-android-start-page.patch; do
      full="$PORT/patches/freecad-gui/$p"
      if ! git apply --cached -p1 "$full" 2>/tmp/chain.err; then
        ok_chain=0
        echo "- 顺序链 \`04 -> 05\` 在 \`$p\` 处失败：$(head -2 /tmp/chain.err | tr '\n' ' ')" >> "$OUT"
        break
      fi
    done
    rm -f "$GIT_INDEX_FILE"
    unset GIT_INDEX_FILE
    [ "$ok_chain" -eq 1 ] && echo "- 顺序链 \`04 -> 05\`（不含 ALL 合集）：✅ 依次 git apply --cached 成功" >> "$OUT"
    ;;
  coin)
    echo "" >> "$OUT"
    echo "| Coin3D 补丁（按序应用到工作树） | 结果 |" >> "$OUT"
    echo "|---|---|" >> "$OUT"
    for p in "$PORT"/patches/coin-android/*.patch; do
      if git apply -p1 --check "$p" 2>/tmp/apply.err && git apply -p1 "$p" 2>>/tmp/apply.err; then
        echo "| \`$(basename "$p")\` | ✅ 适用并已顺序应用 |" >> "$OUT"
      else
        echo "| \`$(basename "$p")\` | ❌ 失败：\`$(head -2 /tmp/apply.err | tr '\n' ' ' | tr -d '|')\` |" >> "$OUT"
        break
      fi
    done
    ;;
  gl4es)
    echo "" >> "$OUT"
    echo "| gl4es 补丁 | 结果 |" >> "$OUT"
    echo "|---|---|" >> "$OUT"
    check_one "$PORT/patches/freecad-gui/gl4es-glext-gles-align.patch" "gl4es-glext-gles-align.patch (-p0)" 0 || true
    ;;
esac
cat "$OUT"
