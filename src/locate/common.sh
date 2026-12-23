# 公共基础工具：环境变量、颜色、JSON 安全转义、HTTP 状态码规范化、输出辅助。
# 由根目录 build.sh 拼接在公共 shebang / set -uo pipefail 之后。

# ---------- 环境变量（与 network.sh 共用的接口） ----------
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
DOH_URL="${DOH_URL:-}"
REQUEST_INTERVAL="${REQUEST_INTERVAL:-0.5}"
TMPDIR_D="${TMPDIR:-/tmp}"
# 私有临时目录：每个脚本实例独占，退出时整目录删除，避免残留与竞态
LOCATE_TMP="$(mktemp -d "$TMPDIR_D/locate.XXXXXXXX")" || {
  echo "错误：无法创建临时目录 $TMPDIR_D" >&2
  exit 2
}
cleanup() {
  net_cleanup
  rm -rf "$LOCATE_TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 调试/测试用：强制协议族检测结果（"4" / "6" / "4 6"），非空时覆盖自动检测
LOCATE_FAMILY_OVERRIDE="${LOCATE_FAMILY_OVERRIDE:-}"
# 调试/测试用：强制走 wget 传输分支（变量名沿用 google-locate.sh 的 YT_FORCE_WGET）
YT_FORCE_WGET="${YT_FORCE_WGET:-0}"

C_R=""; C_G=""; C_Y=""; C_B=""; C_N=""
# 颜色（非 tty / JSON 模式自动关闭）；在 CLI 解析之后调用
locate_colors_init() {
  if [ -t 1 ] && [ "${JSON:-0}" -eq 0 ]; then
    C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'
    C_B=$'\033[1m';  C_N=$'\033[0m'
  else
    C_R=""; C_G=""; C_Y=""; C_B=""; C_N=""
  fi
}

# ---------- JSON 安全转义 ----------
# 逐字节处理（LC_ALL=C），转义控制字符与引号/反斜杠，其余字节原样透传，
# 保证 UTF-8 中文等多字节序列不被拆坏，且任何文本都不会破坏 JSON 结构。
json_escape() {
  local s="${1-}" out="" i c o
  for (( i=0; i<${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      '"')  out+='\"' ;;
      '\')  out+='\\' ;;
      $'\n') out+='\n' ;;
      $'\r') out+='\r' ;;
      $'\t') out+='\t' ;;
      *)
        LC_ALL=C printf -v o '%d' "'$c"
        if (( o < 32 || o == 127 )); then
          printf -v c '\\u%04x' "$o"
        fi
        out+="$c"
        ;;
    esac
  done
  printf '%s' "$out"
}

# ---------- HTTP 状态码规范化 ----------
# curl 连接失败会给出 "000"（带前导零 → 非法 JSON 数字），统一成十进制整数
json_code() {
  local c="${1-}"
  case "$c" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%d' "$((10#$c))" ;;
  esac
}

# ---------- 展示辅助 ----------
# loc_line <标签> <地区> <状态码> <状态文案> <未执行原因> [所用 URL]
# 只依据状态码判断「页面无地区字段」，绝不解析中文文案
loc_line() {
  local label="${1:-}" region="${2-}" st="${3-}" st_label="${4-}" note="${5-}" url="${6-}" reason
  if [ "$url" = "-" ]; then url=""; fi
  if [ -n "$region" ]; then
    if [ -n "$url" ]; then
      printf '  %-16s : %s%s%s  [%s]\n' "$label" "$C_G" "$region" "$C_N" "$url"
    else
      printf '  %-9s : %s%s%s\n' "$label" "$C_G" "$region" "$C_N"
    fi
  elif [ -n "$note" ]; then
    if [ -n "$url" ]; then
      printf '  %-16s : %s未执行%s（%s）  [%s]\n' "$label" "$C_Y" "$C_N" "$note" "$url"
    else
      printf '  %-9s : %s未执行%s（%s）\n' "$label" "$C_Y" "$C_N" "$note"
    fi
  else
    case "$st" in
      OK|NOREGION|NOPREM|CN) reason="页面未返回地区字段" ;;
      "") reason="未知原因" ;;
      *)   reason="$st_label" ;;
    esac
    if [ -n "$url" ]; then
      printf '  %-16s : %s获取失败%s（%s）  [%s]\n' "$label" "$C_R" "$C_N" "$reason" "$url"
    else
      printf '  %-9s : %s获取失败%s（%s）\n' "$label" "$C_R" "$C_N" "$reason"
    fi
  fi
}
