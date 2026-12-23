#!/usr/bin/env bash
# 从 src/locate 下的模块拼接生成 scripts/*-locate.sh。
# 用法：bash build.sh          # 生成产物并做语法自检
#       bash build.sh --check  # 仅核对产物一致性，不写回

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$ROOT/src/locate"
OUT_DIR="$ROOT/scripts"

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--check" ]; }; then
  echo "未知参数（用法：bash build.sh [--check]）" >&2
  exit 2
fi
CHECK=0
[ "$#" -eq 1 ] && CHECK=1

err=0
tmp=""

# 约定顺序：common.sh → network.sh → probes/common.sh → 平台探针 → runner.sh → 入口
# 两份产物共用这一份顺序定义，模块自检列表也由它推导
modules_for() {
  case "$1" in
    google) printf '%s\n' \
      common.sh network.sh probes/common.sh \
      probes/youtube.sh runner.sh google.sh ;;
    meta)   printf '%s\n' \
      common.sh network.sh probes/common.sh \
      probes/instagram.sh probes/meta_legal.sh runner.sh meta.sh ;;
    *) return 1 ;;
  esac
}

TARGETS=(
  "google-locate.sh:google"
  "meta-locate.sh:meta"
)

cleanup() { [ -n "$tmp" ] && rm -f "$tmp"; }
trap cleanup EXIT

# 所有模块必须存在且语法正确，任一失败即中止
echo "== 模块语法自检 =="
for mod in $({ modules_for google; modules_for meta; } | awk '!seen[$0]++'); do
  f="$SRC/$mod"
  if [ ! -f "$f" ]; then
    echo "  缺失模块: $f" >&2
    err=1
  elif ! bash -n "$f"; then
    echo "  语法错误: $f" >&2
    err=1
  else
    echo "  OK        $f"
  fi
done
[ "$err" -eq 0 ] || { echo "模块自检未通过，中止" >&2; exit 1; }

# 固定头 + 逐文件原样拼接，不做任何文本替换；模块末尾缺换行时补齐，防止粘连
emit() {
  local kind="$1" mod
  printf '#!/usr/bin/env bash\n'
  printf 'set -uo pipefail\n'
  printf '# 警告：本文件由 build.sh 自动生成，请勿直接编辑；请修改 src/locate 下的模块后重新构建。\n'
  while IFS= read -r mod; do
    cat "$SRC/$mod" || return 1
    if [ "$(tail -c 1 "$SRC/$mod" | wc -l)" -eq 0 ]; then
      printf '\n' || return 1
    fi
  done < <(modules_for "$kind")
}

if [ "$CHECK" -eq 1 ]; then
  echo "== 产物一致性核对 =="
  for spec in "${TARGETS[@]}"; do
    out="$OUT_DIR/${spec%%:*}"
    kind="${spec#*:}"
    tmp="$(mktemp)" || { err=1; continue; }
    if ! emit "$kind" > "$tmp" || ! bash -n "$tmp"; then
      echo "  构建内容异常: $out" >&2
      err=1
    elif [ ! -f "$out" ]; then
      echo "  缺失产物: $out" >&2
      err=1
    elif ! cmp -s "$tmp" "$out"; then
      echo "  内容不一致: $out（请运行 bash build.sh 重新生成）" >&2
      err=1
    else
      mode="$(stat -c %a "$out" 2>/dev/null)"
      if [ "$mode" != "644" ]; then
        echo "  权限非 0644: $out ($mode)" >&2
        err=1
      else
        echo "  一致 OK     $out (0644)"
      fi
    fi
    rm -f "$tmp"
    tmp=""
  done
  exit "$err"
fi

if ! mkdir -p "$OUT_DIR"; then
  echo "无法创建产物目录: $OUT_DIR" >&2
  exit 1
fi

echo "== 生成产物 =="
for spec in "${TARGETS[@]}"; do
  base="${spec%%:*}"
  out="$OUT_DIR/$base"
  kind="${spec#*:}"
  tmp="$(mktemp "$OUT_DIR/.${base}.XXXXXX")" || { err=1; continue; }
  if emit "$kind" > "$tmp" && chmod 0644 "$tmp" && bash -n "$tmp" && mv -f "$tmp" "$out"; then
    tmp=""
    echo "  生成 OK     $out (0644)"
  else
    echo "  生成失败    $out" >&2
    rm -f "$tmp"
    tmp=""
    err=1
  fi
done
exit "$err"
