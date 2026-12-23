# YouTube 独立探针：https://www.youtube.com/premium
# 从 SSR HTML 抓 "contentRegion":"XX"；关键字判断可用性；DNS 通配符/官方解析集判定。

YT_URL="https://www.youtube.com/premium"
YT_MIN_SIZE=1000
YT_HOST="www.youtube.com"

# 原则（主体摘自 xykt/IPQuality 的 MediaUnlockTest_YouTube_Premium）：
#   1. 带伪装 cookie 请求 https://www.youtube.com/premium
#   2. 从返回 HTML 里抓 "contentRegion":"XX" —— Google 边缘节点判定的地区
#   3. grep 关键字判断可用性：ad-free / not available in your country / google.cn
#   4. dig/nslookup 看域名是否被解析到私网地址 + 随机子域看是否通配符应答

classify_html() {        # classify_html <name> <file> <http_code>
  local name="${1:-}" f="${2:-}" n="" v
  [ -n "$name" ] || return 0
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 0
  if grep -q 'www\.google\.cn' "$f"; then
    RESULT_ST[n]="CN";     RESULT_LABEL[n]="被重定向至 google.cn"
  elif grep -q 'not available in your country' "$f"; then
    RESULT_ST[n]="NOPREM"; RESULT_LABEL[n]="该地区不提供 Premium"
  elif grep -q 'ad-free' "$f"; then
    RESULT_ST[n]="OK";     RESULT_LABEL[n]="解锁"
  else
    RESULT_ST[n]="FAILED"; RESULT_LABEL[n]="页面特征未识别（YouTube 可能改了文案）"
  fi
  # 地区：contentRegion 为主，GL / countryCode 兜底（取最后一次出现，与上游 xykt/IPQuality 保持一致）
  v=$(grep -o '"contentRegion":"[^"]*"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  [ -z "$v" ] && v=$(grep -o '"GL":"[A-Z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  [ -z "$v" ] && v=$(grep -o '"countryCode":"[A-Z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  RESULT_REGION[n]="$v"
}

# 统一调度按 kind 分发分类函数；网络层仍按 youtube 设置浏览器头
classify_youtube() { classify_html "$@"; }
