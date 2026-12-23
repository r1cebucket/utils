# Meta 法律页地理重定向独立探针：https://www.meta.com/legal/
# 必须带浏览器 Sec-Fetch-* 头；返回 302，Location: https://www.meta.com/<cc>/legal/。
# 地区码恒为域名之后的第一段路径（小写 2 位字母）。

META_LEGAL_URL="https://www.meta.com/legal/"
META_LEGAL_HOST="www.meta.com"

classify_legal() {       # classify_legal <name> <file> <http_code>
  local name="${1:-}" f="${2:-}" n="" loc v=""
  [ -n "$name" ] || return 0
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 0
  # 只取最后一个 Location 头（大小写不敏感），去掉 CR 与首尾空白
  loc=$(grep -i '^[[:space:]]*Location:' "$f" 2>/dev/null | tail -1 | sed 's/\r$//; s/^[[:space:]]*[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:[[:space:]]*//; s/[[:space:]]*$//')
  RESULT_LOCATION[n]="$loc"
  # 只接受 https://www.meta.com/<2 位字母>/... 形式的 Location，地区码恒为第一段路径
  if [[ "$loc" =~ ^https://www\.meta\.com/([A-Za-z]{2})(/|$) ]]; then
    v="${BASH_REMATCH[1]}"
    v="${v^^}"
  fi
  if [ -n "$v" ]; then
    RESULT_ST[n]="OK"; RESULT_LABEL[n]="有地区信号"; RESULT_REGION[n]="$v"
  else
    RESULT_ST[n]="NOREGION"; RESULT_LABEL[n]="302 无有效 Location 地区码"; RESULT_REGION[n]=""
  fi
}

# 兼容旧调用名
classify_headers() { classify_legal "$@"; }
