# Instagram SSR 独立探针：https://www.instagram.com/
# 只认 SSR 首屏 JSON 里 PolarisSiteData 的 country_code（2 位字母）。

IG_URL="https://www.instagram.com/"
IG_MIN_SIZE=2000
IG_HOST="www.instagram.com"

# 只认 SSR blob 里 PolarisSiteData 的 country_code，不接受任何别的猜测
# country_code 为 null 时下面这条 grep 命中不了（要求恰好 2 个字母），结果自然是空
ig_region() {            # ig_region <file> → 打印 XX / 空
  local f="${1:-}" v
  v=$(grep -o '"country_code":"[A-Za-z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  printf '%s' "$v"
}

classify_html() {        # classify_html <name> <file> <http_code>
  local name="${1:-}" f="${2:-}" n="" v
  [ -n "$name" ] || return 0
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 0
  if ! grep -q 'PolarisSiteData' "$f"; then
    RESULT_ST[n]="FAILED"; RESULT_LABEL[n]="页面结构不识别（IG 可能改了渲染方式）"
    RESULT_REGION[n]=""; return 0
  fi
  v=$(ig_region "$f")
  if [ -n "$v" ]; then
    RESULT_ST[n]="OK"; RESULT_LABEL[n]="有地区信号"
  else
    RESULT_ST[n]="NOREGION"; RESULT_LABEL[n]="页面正常但 country_code 为空"
  fi
  RESULT_REGION[n]="$v"
}

# 统一调度按 kind 分发分类函数；网络层仍按 instagram 设置浏览器头
classify_instagram() { classify_html "$@"; }
