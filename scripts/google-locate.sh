#!/usr/bin/env bash
# =============================================================================
# google-locate.sh  —  YouTube 地区归属检测：本地 DNS 通道 + 直连通道 双路对照
#
# 原理（主体摘自 xykt/IPQuality 的 MediaUnlockTest_YouTube_Premium）：
#   1. 带伪装 cookie 请求 https://www.youtube.com/premium
#   2. 从返回 HTML 里抓 "contentRegion":"XX"  —— Google 边缘节点判定的地区
#   3. grep 关键字判断可用性：ad-free / not available in your country / google.cn
#   4. dig/nslookup 看域名是否被解析到私网地址 + 随机子域看是否通配符应答
#
# 双通道（默认同时跑，结果并列输出）：
#   通道 A「本地解析」：系统 DNS 请求 —— DNS 解锁生效时走中继，地区=解锁商出口国
#   通道 B「直连」    ：DoH 取 Google 官方解析后直连 —— 地区=本机真实归属
#
# 依赖：curl 或 wget 任一（自动选择，优先 curl）；解析用 dig/nslookup/getent 任一。
#       wget 模式下通道 B 需要可写 /etc/hosts（即 root）才能固定解析结果；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。
#
# 用法：
#   ./google-locate.sh             # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
#                                  #   只有一种时只测那一种；都没有时回退 IPv4
#   ./google-locate.sh -N          # 只测通道 A（省一次请求）
#   ./google-locate.sh -D https://dns.google/resolve    # 指定 DoH 服务器
#   ./google-locate.sh -6          # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
#   ./google-locate.sh -x http://127.0.0.1:8080         # 走 HTTP 代理（不做通道 B）
#   ./google-locate.sh -j          # 输出 JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
#   ./google-locate.sh -r          # 保留原始 HTML 到 ./yt-premium.{local,direct}.html
#                                  #   v4/v6 都测时文件名加 .v4/.v6：./yt-premium.local.v4.html
#   ./google-locate.sh -i page.html  # 离线分析已保存的 HTML（加 -a 才跑通道 B）
# =============================================================================

set -uo pipefail

IP_VER=4
IP_VER_SET=0
PROXY=""
JSON=0
RAW=0
TIMEOUT=15
IN_HTML=""
MODE_DIRECT="always"     # always / never
EXPLICIT_A=0
DOH_URL=""
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
# 调试/测试用：强制检测结果（"4" / "6" / "4 6"），非空时覆盖自动检测
LOCATE_FAMILY_OVERRIDE="${LOCATE_FAMILY_OVERRIDE:-}"

# 用法文本（-h）。与文件头部注释保持同步：改一处必须同步另一处
usage() {
  cat <<'USAGE'
=============================================================================
google-locate.sh  —  YouTube 地区归属检测：本地 DNS 通道 + 直连通道 双路对照

原理（主体摘自 xykt/IPQuality 的 MediaUnlockTest_YouTube_Premium）：
  1. 带伪装 cookie 请求 https://www.youtube.com/premium
  2. 从返回 HTML 里抓 "contentRegion":"XX"  —— Google 边缘节点判定的地区
  3. grep 关键字判断可用性：ad-free / not available in your country / google.cn
  4. dig/nslookup 看域名是否被解析到私网地址 + 随机子域看是否通配符应答

双通道（默认同时跑，结果并列输出）：
  通道 A「本地解析」：系统 DNS 请求 —— DNS 解锁生效时走中继，地区=解锁商出口国
  通道 B「直连」    ：DoH 取 Google 官方解析后直连 —— 地区=本机真实归属

依赖：curl 或 wget 任一（自动选择，优先 curl）；解析用 dig/nslookup/getent 任一。
      wget 模式下通道 B 需要可写 /etc/hosts（即 root）才能固定解析结果；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。

用法：
  ./google-locate.sh             # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
                                 #   只有一种时只测那一种；都没有时回退 IPv4
  ./google-locate.sh -N          # 只测通道 A（省一次请求）
  ./google-locate.sh -D https://dns.google/resolve    # 指定 DoH 服务器
  ./google-locate.sh -6          # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
  ./google-locate.sh -x http://127.0.0.1:8080         # 走 HTTP 代理（不做通道 B）
  ./google-locate.sh -j          # 输出 JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
  ./google-locate.sh -r          # 保留原始 HTML 到 ./yt-premium.{local,direct}.html
                                 #   v4/v6 都测时文件名加 .v4/.v6：./yt-premium.local.v4.html
  ./google-locate.sh -i page.html  # 离线分析已保存的 HTML（加 -a 才跑通道 B）
=============================================================================
USAGE
}

while getopts ":46x:i:D:jaNrh" opt; do
  case "$opt" in
    4) IP_VER=4; IP_VER_SET=1 ;;
    6) IP_VER=6; IP_VER_SET=1 ;;
    x) PROXY="$OPTARG" ;;
    i) IN_HTML="$OPTARG" ;;
    D) DOH_URL="$OPTARG" ;;
    j) JSON=1 ;;
    a) MODE_DIRECT="always"; EXPLICIT_A=1 ;;
    N) MODE_DIRECT="never" ;;
    r) RAW=1 ;;
    h) usage; exit 0 ;;
    *) echo "未知参数，-h 查看用法" >&2; exit 2 ;;
  esac
done

# ---------- 颜色（非 tty 时自动关闭） ----------
if [ -t 1 ] && [ "$JSON" -eq 0 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'
  C_B=$'\033[1m';  C_N=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_N=""
fi

# ---------- 传输层探测：curl 优先，退回 wget ----------
HAVE_CURL=0; HAVE_WGET=0; WGET_BUSYBOX=0
command -v curl >/dev/null 2>&1 && HAVE_CURL=1
if command -v wget >/dev/null 2>&1; then
  HAVE_WGET=1
  # GNU wget 的 --help 首行含 "GNU Wget"；busybox wget 没有 --version，只吐 usage
  wget --help 2>&1 | grep -qi 'gnu wget' || WGET_BUSYBOX=1
fi
if [ "$HAVE_CURL" -eq 0 ] && [ "$HAVE_WGET" -eq 0 ]; then
  echo "错误：需要 curl 或 wget 之一（apt install curl / apk add curl）" >&2
  exit 3
fi
if [ "$HAVE_CURL" -eq 1 ]; then TRANSPORT="curl"; else TRANSPORT="wget"; fi
# 调试/测试用：强制走 wget 分支（YT_FORCE_WGET=1），便于在没有 curl 的环境外验证逻辑
[ "${YT_FORCE_WGET:-0}" = "1" ] && HAVE_CURL=0 && TRANSPORT="wget"
if [ -n "$PROXY" ]; then
  export http_proxy="$PROXY" https_proxy="$PROXY"
  # wget 不支持 socks，只有 curl 支持
  case "$PROXY" in
    socks*) [ "$HAVE_CURL" -eq 0 ] && { echo "错误：wget 不支持 socks 代理，请安装 curl" >&2; exit 3; } ;;
  esac
fi

# ---------- 公网协议族自动检测 ----------
is_private_v4() {
  case "$1" in
    10.*|127.*|0.*|192.168.*|169.254.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    198.1[89].*) return 0 ;;   # RFC2544 benchmark 段，clash fake-ip / DNS 解锁常用
    *) return 1 ;;
  esac
}

is_private_v6() {
  case "${1,,}" in
    ::1|fe80:*|fc*|fd*) return 0 ;;
    *) return 1 ;;
  esac
}

# 出口探测：直连 Cloudflare trace 读 ip= 行；busybox wget 不能强制协议族
egress_family_present() {  # egress_family_present <4|6>
  local fam="$1" url ip
  if [ "$fam" -eq 6 ]; then
    url="https://[2606:4700:4700::1111]/cdn-cgi/trace"
  else
    url="https://1.1.1.1/cdn-cgi/trace"
  fi
  if [ "$HAVE_CURL" -eq 1 ]; then
    ip=$(curl -s --max-time 5 "-$fam" "$url" 2>/dev/null | sed -n 's/^ip=//p' | head -1)
  elif [ "$WGET_BUSYBOX" -eq 0 ]; then
    ip=$(wget -q -T 5 "-$fam" -O - "$url" 2>/dev/null | sed -n 's/^ip=//p' | head -1)
  else
    return 1   # busybox wget 无法指定 -4/-6，视为不存在
  fi
  [ -n "$ip" ] || return 1
  if [ "$fam" -eq 6 ]; then
    is_private_v6 "$ip" && return 1
  else
    is_private_v4 "$ip" && return 1
  fi
  return 0
}

# 先看本机全局地址，没有则回退到真实出口探测
detect_family() {         # detect_family <4|6> → 有公网地址则返回 0
  local fam="$1" a found=0
  if command -v ip >/dev/null 2>&1; then
    while IFS= read -r a; do
      a="${a%%/*}"
      [ -n "$a" ] || continue
      if [ "$fam" -eq 6 ]; then
        is_private_v6 "$a" || { found=1; break; }
      else
        is_private_v4 "$a" || { found=1; break; }
      fi
    done < <(ip -o -"$fam" addr show scope global 2>/dev/null \
             | awk '{for(i=1;i<=NF;i++) if($i=="inet"||$i=="inet6") print $(i+1)}')
    [ "$found" -eq 1 ] && return 0
  fi
  egress_family_present "$fam"
}

# 仅在未显式指定协议族/代理/离线分析时自动选择；-j、-N 仍照常自动选择
AUTO_SELECT=1
[ "$IP_VER_SET" -eq 1 ] && AUTO_SELECT=0
[ -n "$PROXY" ] && AUTO_SELECT=0
[ -n "$IN_HTML" ] && AUTO_SELECT=0

DUAL=0
if [ "$AUTO_SELECT" -eq 1 ]; then
  # 调试/测试用：LOCATE_FAMILY_OVERRIDE 非空时直接替换检测结果（"4" / "6" / "4 6"）
  FAMILIES="$LOCATE_FAMILY_OVERRIDE"
  if [ -z "$FAMILIES" ]; then
    detect_family 4 && FAMILIES="4"
    detect_family 6 && FAMILIES="${FAMILIES:+$FAMILIES }6"
  fi

  case "$FAMILIES" in
    "4 6"|"6 4") DUAL=1 ;;
    "4") IP_VER=4 ;;
    "6") IP_VER=6 ;;
    ""|*)
      # 一种都没有（或未知值）：保持原 IPv4 行为，仅提示一次
      if [ -z "$FAMILIES" ]; then
        echo "提示：未检测到公网 v4/v6，回退 IPv4 检测" >&2
      fi
      IP_VER=4
      ;;
  esac
fi

UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
# CONSENT 必带：欧盟出口不带它会返回 cookie 墙页，拿不到正文
# 其余 cookie 只为稳定会话；地区判定只认边缘节点按 IP 写入的 contentRegion，与 PREF 的 tz 无关
COOKIE="YSC=BiCUU3-5Gdk; CONSENT=YES+cb.20220301-11-p0.en+FX+700; GPS=1; VISITOR_INFO1_LIVE=4VwPMkB7W5A; PREF=tz=Asia.Shanghai; _gcl_au=1.1.1809531354.1646633279"
YT_URL="https://www.youtube.com/premium"
# 目标站点请求节流：相邻两次目标请求之间至少间隔 REQUEST_INTERVAL 秒（DoH / trace 不计）
REQUEST_INTERVAL="${REQUEST_INTERVAL:-0.5}"
LAST_TARGET_END=0

TMPDIR_D="${TMPDIR:-/tmp}"
HTML1="$(mktemp "$TMPDIR_D/yt-unlock.XXXXXX.1.html")"
HTML2="$(mktemp "$TMPDIR_D/yt-unlock.XXXXXX.2.html")"
JSON4=""
JSON6=""
HOSTS_BAK=""
HOSTS_ADDED=0

hosts_override_off() {
  if [ "$HOSTS_ADDED" -eq 1 ] && [ -n "$HOSTS_BAK" ] && [ -r "$HOSTS_BAK" ]; then
    cat "$HOSTS_BAK" > "$HOSTS_FILE" 2>/dev/null
  fi
  HOSTS_ADDED=0
  [ -n "$HOSTS_BAK" ] && rm -f "$HOSTS_BAK"
  HOSTS_BAK=""
}
cleanup() {
  hosts_override_off
  rm -f "$HTML1" "$HTML2" ${JSON4:+"$JSON4"} ${JSON6:+"$JSON6"} ${HOSTS_BAK:+"$HOSTS_BAK"}
}
trap cleanup EXIT INT TERM

# ---------- 传输抽象 ----------
LAST_RC=0
LAST_CODE=0
MIN_SIZE=1000            # 响应太短视为失败（离线分析模式置 0）

# 目标站点请求节流：只在上一次目标请求结束后不足 REQUEST_INTERVAL 秒时补 sleep（首次不等待）
throttle_target_request() {
  local now wait
  now=$(date +%s.%N)
  if [ "$LAST_TARGET_END" != 0 ]; then
    wait=$(awk -v i="$REQUEST_INTERVAL" -v e="$LAST_TARGET_END" -v n="$now" \
      'BEGIN { d = i - (n - e); if (d > 0) printf "%.3f", d; else printf "0" }')
    [ "$wait" != "0" ] && sleep "$wait"
  fi
  LAST_TARGET_END=$(date +%s.%N)
}

fetch_html() {           # fetch_html <输出文件> [curl 专用额外参数...]
  local out="$1"; shift
  throttle_target_request
  LAST_CODE=0
  if [ "$HAVE_CURL" -eq 1 ]; then
    LAST_CODE=$(curl "${CURL_OPTS[@]}" "$@" -o "$out" -w '%{http_code}' \
      -A "$UA" -H "Accept-Language: en" -b "$COOKIE" "$YT_URL" 2>/dev/null)
    LAST_RC=$?
    LAST_TARGET_END=$(date +%s.%N)
    return
  fi
  # ---- wget 分支（GNU / busybox 参数集不同） ----
  local w=( -O "$out" -T "$TIMEOUT" -U "$UA"
            --header="Accept-Language: en" --header="Cookie: $COOKIE" )
  [ "$WGET_BUSYBOX" -eq 0 ] && w+=( "-$IP_VER" )
  [ -n "$PROXY" ] && [ "$WGET_BUSYBOX" -eq 1 ] && w+=( -Y on )
  if [ "$WGET_BUSYBOX" -eq 1 ]; then
    wget -q "${w[@]}" "$YT_URL" 2>/dev/null
    LAST_RC=$?
  else
    local err
    err=$(wget --no-verbose -S "${w[@]}" "$YT_URL" 2>&1)
    LAST_RC=$?
    LAST_CODE=$(printf '%s\n' "$err" | grep -o 'HTTP/[0-9.]* [0-9]\{3\}' | tail -1 | awk '{print $2}')
    [ -z "$LAST_CODE" ] && LAST_CODE=0
  fi
  LAST_TARGET_END=$(date +%s.%N)
}

http_get() {             # http_get <url> ["Header: value"...] → 正文
  local url="$1"; shift
  local h=() x
  if [ "$HAVE_CURL" -eq 1 ]; then
    for x in "$@"; do h+=( -H "$x" ); done
    curl -s --max-time 8 "${h[@]}" "$url" 2>/dev/null
  else
    for x in "$@"; do h+=( --header="$x" ); done
    wget -q -T 8 -O - "${h[@]}" "$url" 2>/dev/null
  fi
}

# ---------- 通用判定 ----------
classify_html() {        # classify_html <html文件>
  local f="$1" size
  size=$(wc -c < "$f" 2>/dev/null | tr -d ' '); size=${size:-0}
  ST=""; ST_LABEL=""; REGION=""

  if [ "$LAST_RC" -ne 0 ] || [ "$size" -lt "$MIN_SIZE" ]; then
    ST="FAILED"; ST_LABEL="连接失败"; return
  fi
  if grep -q 'www\.google\.cn' "$f"; then
    ST="CN";     ST_LABEL="被重定向至 google.cn"
  elif grep -q 'not available in your country' "$f"; then
    ST="NOPREM"; ST_LABEL="该地区不提供 Premium"
  elif grep -q 'ad-free' "$f"; then
    ST="OK";     ST_LABEL="解锁"
  else
    ST="FAILED"; ST_LABEL="页面特征未识别（YouTube 可能改了文案）"
  fi

  # 地区：contentRegion 为主，GL / countryCode 兜底（取最后一次出现，与上游 xykt/IPQuality 保持一致）
  REGION=$(grep -o '"contentRegion":"[^"]*"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  [ -z "$REGION" ] && REGION=$(grep -o '"GL":"[A-Z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  [ -z "$REGION" ] && REGION=$(grep -o '"countryCode":"[A-Z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
}

probe_family() {         # probe_family <4|6>
  IP_VER="$1"
  CURL_OPTS=(-sSL --max-time "$TIMEOUT" "-$IP_VER")
  [ -n "$PROXY" ] && CURL_OPTS+=(--proxy "$PROXY")
  # 两族共用临时文件：清空，避免上一次的内容让失败的一族报出旧 html_size
  : > "$HTML1" 2>/dev/null
  : > "$HTML2" 2>/dev/null

# ---------- 通道 A：本地解析 ----------
if [ -n "$IN_HTML" ]; then
  if [ ! -r "$IN_HTML" ]; then echo "读不到文件: $IN_HTML" >&2; exit 2; fi
  cp "$IN_HTML" "$HTML1" 2>/dev/null || exit 2
  LAST_RC=0; LAST_CODE=200; MIN_SIZE=0
else
  fetch_html "$HTML1"
fi
classify_html "$HTML1"
A_ST="$ST"; A_LABEL="$ST_LABEL"; A_REGION="$REGION"
HTTP_CODE=$LAST_CODE
HTML_SIZE=$(wc -c < "$HTML1" 2>/dev/null | tr -d ' '); HTML_SIZE=${HTML_SIZE:-0}

if [ "$RAW" -eq 1 ]; then
  cp "$HTML1" "./yt-premium.local${LOCATE_RAW_SUFFIX:-}.html" 2>/dev/null && echo "通道 A HTML: ./yt-premium.local${LOCATE_RAW_SUFFIX:-}.html" >&2
fi

# ---------- 判定本地解析是否被改写 ----------
# 统一解析：优先 dig，其次 nslookup，最后 getent（glibc 自带，最通用）
resolve_host() {
  local host="$1" out="" qtype
  qtype="$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)"
  if command -v dig >/dev/null 2>&1; then
    # dig 的 -4/-6 是「仅用该版本传输 DNS 查询」，纯 v6 容器里 resolv.conf 常是
    # 127.0.0.11 / 127.0.0.53 这类 v4 stub，会直接失败；故空结果再不带版本重试一次
    out=$(dig +short "-$IP_VER" "$host" "$qtype" 2>/dev/null | grep -E '^[0-9a-fA-F:.]+$' | head -1)
    if [ -z "$out" ]; then
      out=$(dig +short "$host" "$qtype" 2>/dev/null | grep -E '^[0-9a-fA-F:.]+$' | head -1)
    fi
  fi
  if [ -z "$out" ] && command -v nslookup >/dev/null 2>&1; then
    out=$(nslookup "-type=$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)" "$host" 2>/dev/null \
          | awk '/^Address: /{print $2}' | grep -E '^[0-9a-fA-F:.]+$' | head -1)
  fi
  if [ -z "$out" ] && command -v getent >/dev/null 2>&1; then
    out=$(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | grep -E '^[0-9a-fA-F:.]+$' \
          | { if [ "$IP_VER" -eq 6 ]; then grep ':' ; else grep -v ':' ; fi; } | head -1)
  fi
  printf '%s' "$out"
}

LOCAL_DNS_IP=$(resolve_host www.youtube.com)
DNS_VERDICT=""; DNS_DETAIL=""

if [ -z "$LOCAL_DNS_IP" ]; then
  DNS_VERDICT="UNKNOWN"; DNS_DETAIL="DNS 解析失败"
elif [ "$IP_VER" -eq 6 ]; then
  if is_private_v6 "$LOCAL_DNS_IP"; then
    DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到内网 IPv6 $LOCAL_DNS_IP"
  else
    DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $LOCAL_DNS_IP"
  fi
else
  if is_private_v4 "$LOCAL_DNS_IP"; then
    DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到非公网 IP $LOCAL_DNS_IP（DNS 解锁 / fake-ip）"
  else
    DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $LOCAL_DNS_IP"
  fi
fi

# 通配符 DNS 探测：不存在的随机子域居然能解析 → DNS 在应答一切
WILD_IP=$(resolve_host "test$RANDOM$RANDOM.www.youtube.com")
if [ -n "$WILD_IP" ]; then
  DNS_VERDICT="VIADNS"; DNS_DETAIL="$DNS_DETAIL；通配符 DNS 应答 $WILD_IP"
fi

# ---------- 通道 B：DoH 直连 ----------
B_ST=""; B_LABEL=""; B_REGION=""; B_NOTE=""; EGRESS_IP=""; EGRESS_LOC=""
DOH_USED=""; REAL_IP=""; DOH_SET=""; DNS_REWRITTEN=0; DIRECT_RUN=0

doh_endpoints() {        # doh_endpoints → 每行一个 DoH 端点；doh_answers 与 --doh-url 共用这一份，防两处漂移
  [ -n "$DOH_URL" ] && printf '%s\n' "$DOH_URL"
  if [ "$IP_VER" -eq 6 ]; then
    # 末位那条 v4 端点是给有 NAT64 的环境兜底用的，保留
    printf '%s\n' "https://[2606:4700:4700::1111]/dns-query" \
                  "https://[2001:4860:4860::8888]/dns-query" \
                  "https://1.1.1.1/dns-query"
  else
    printf '%s\n' "https://1.1.1.1/dns-query" "https://dns.google/resolve"
  fi
}

doh_answers() {          # doh_answers <host> <A|AAAA> → 每行一个 IP
  local host="$1" typ="$2" ep out ips
  # 逐行读而不是词分割：v6 字面量里的方括号不能被当成 glob
  while IFS= read -r ep; do
    [ -n "$ep" ] || continue
    out=$(http_get "${ep}?name=${host}&type=${typ}" "accept: application/dns-json")
    [ -z "$out" ] && continue
    ips=$(printf '%s' "$out" | grep -o '"data": *"[0-9a-fA-F.:]*"' \
          | sed 's/.*"\([0-9a-fA-F.:]*\)"$/\1/')
    if [ -n "$ips" ]; then printf '%s\n' "$ips"; return 0; fi
  done < <(doh_endpoints)
  return 1
}

hosts_override_on() {    # hosts_override_on <ip> —— 临时把域名钉到指定 IP
  local ip="$1"
  [ -w "$HOSTS_FILE" ] || return 1
  HOSTS_BAK=$(mktemp "$TMPDIR_D/yt-hosts.XXXXXX") || return 1
  cp "$HOSTS_FILE" "$HOSTS_BAK" 2>/dev/null || return 1
  printf '\n# google-locate.sh temporary\n%s www.youtube.com\n' "$ip" >> "$HOSTS_FILE" 2>/dev/null || return 1
  HOSTS_ADDED=1
  return 0
}

if [ -n "$PROXY" ]; then
  B_NOTE="已指定代理，无法绕过代理自身解析，跳过通道 B"
elif [ "$MODE_DIRECT" = "never" ]; then
  B_NOTE="已用 -N 关闭通道 B"
elif [ -n "$IN_HTML" ] && [ "$EXPLICIT_A" -eq 0 ]; then
  B_NOTE="离线分析模式，跳过通道 B（加 -a 可强制）"
else
  DIRECT_RUN=1
  # B0. 取 Google 官方解析集，用于判断本地解析是否被改写
  DOH_SET=$(doh_answers www.youtube.com "$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)")
  REAL_IP=$(printf '%s' "$DOH_SET" | head -1)
  if [ -n "$LOCAL_DNS_IP" ] && [ -n "$DOH_SET" ]; then
    printf '%s\n' "$DOH_SET" | grep -qxF "$LOCAL_DNS_IP" || DNS_REWRITTEN=1
  fi

  if [ "$HAVE_CURL" -eq 1 ]; then
    # B1. curl 自带 DoH：整条重定向链都走 DoH
    # 默认值与重试值都从 doh_endpoints 取前两条（mapfile 逐行读，方括号不当 glob）
    mapfile -t DOH_EPS < <(doh_endpoints)
    DOH_TRY="${DOH_EPS[0]:-}"
    DOH_RETRY="${DOH_EPS[1]:-}"
    fetch_html "$HTML2" --doh-url "$DOH_TRY"
    if [ "$LAST_RC" -ne 0 ] && [ -z "$DOH_URL" ] && [ -n "$DOH_RETRY" ]; then
      DOH_TRY="$DOH_RETRY"
      fetch_html "$HTML2" --doh-url "$DOH_TRY"
    fi
    if [ "$LAST_RC" -eq 0 ]; then
      DOH_USED="$DOH_TRY"
    elif [ -n "$REAL_IP" ]; then
      # B2. 退回手工 DoH 解析 + --resolve 固定解析
      # v6 字面量 curl 要求方括号包裹：--resolve "host:443:[ip]"；v4 保持原样
      DOH_USED="manual-doh → $REAL_IP"
      case "$REAL_IP" in
        *:*) RESOLVE_ARG="www.youtube.com:443:[${REAL_IP}]" ;;
        *)   RESOLVE_ARG="www.youtube.com:443:${REAL_IP}" ;;
      esac
      fetch_html "$HTML2" --resolve "$RESOLVE_ARG"
    fi
  else
    # B1'. wget 没有 --resolve / --doh-url，只能临时改 hosts 固定解析
    if [ -n "$REAL_IP" ] && hosts_override_on "$REAL_IP"; then
      DOH_USED="wget + $HOSTS_FILE 临时覆盖 → $REAL_IP"
      fetch_html "$HTML2"
      hosts_override_off
    elif [ -z "$REAL_IP" ]; then
      B_NOTE="DoH 解析失败，无法直连"
    else
      B_NOTE="$HOSTS_FILE 不可写（需 root），wget 无法固定解析结果；装 curl 可启用通道 B"
    fi
  fi

  if [ -n "$DOH_USED" ]; then
    classify_html "$HTML2"
    B_ST="$ST"; B_LABEL="$ST_LABEL"; B_REGION="$REGION"
    [ "$RAW" -eq 1 ] && cp "$HTML2" "./yt-premium.direct${LOCATE_RAW_SUFFIX:-}.html" 2>/dev/null \
      && echo "通道 B HTML: ./yt-premium.direct${LOCATE_RAW_SUFFIX:-}.html" >&2

    # B3. Cloudflare 视角的真实出口（纯 IP 访问，不需要 DNS；v6 走证书 SAN 里的 v6 字面量）
    if [ "$IP_VER" -eq 6 ]; then
      TRACE_URL="https://[2606:4700:4700::1111]/cdn-cgi/trace"
    else
      TRACE_URL="https://1.1.1.1/cdn-cgi/trace"
    fi
    TRACE=$(http_get "$TRACE_URL")
    EGRESS_IP=$(printf '%s' "$TRACE" | sed -n 's/^ip=//p' | head -1)
    EGRESS_LOC=$(printf '%s' "$TRACE" | sed -n 's/^loc=//p' | head -1)

    # B4. 本地解析不在官方解析集且两路地区不同 → 确认是 DNS 改写
    if [ "$DNS_REWRITTEN" -eq 1 ] && [ "$DNS_VERDICT" = "NATIVE" ] \
       && [ -n "$B_REGION" ] && [ -n "$A_REGION" ] && [ "$A_REGION" != "$B_REGION" ]; then
      DNS_VERDICT="VIADNS"
      DNS_DETAIL="$DNS_DETAIL；本地解析 $LOCAL_DNS_IP 不在 Google 官方解析集内"
    fi
  fi
fi

# ---------- 结论 ----------
VERDICT=""
if [ -n "$B_ST" ]; then
  if [ "$B_ST" = "FAILED" ]; then
    VERDICT="直连不通 —— 本机只能靠本地解析（DNS 解锁）访问 YouTube"
  elif [ "$B_ST" = "CN" ]; then
    VERDICT="直连被识别为中国大陆 —— 本地解析掩盖了真实归属"
  elif [ "$A_ST" = "OK" ] && [ -n "$A_REGION" ] && [ -n "$B_REGION" ] && [ "$A_REGION" != "$B_REGION" ]; then
    VERDICT="本机真实地区 ${B_REGION}；本地解析（DNS 解锁）把 YouTube 出口伪装成 ${A_REGION}"
  elif [ -n "$A_REGION" ] && [ "$A_REGION" = "$B_REGION" ]; then
    if [ "$DNS_VERDICT" = "VIADNS" ]; then
      VERDICT="本地解析已被改写（fake-ip / 通配符），但两路出口地区都是 ${B_REGION}"
    else
      VERDICT="两路地区一致（${B_REGION}）—— 本地解析未改写出口归属"
    fi
  else
    VERDICT="直连 ${B_LABEL}${B_REGION:+ ${B_REGION}}；本地 ${A_LABEL}${A_REGION:+ ${A_REGION}}"
  fi
  if [ -n "$EGRESS_LOC" ] && [ -n "$B_REGION" ] && [ "$EGRESS_LOC" != "$B_REGION" ]; then
    VERDICT="$VERDICT（注：Cloudflare 看到出口在 ${EGRESS_LOC}，Google 判定为 ${B_REGION}）"
  fi
fi

# curl 连接失败时会给出 "000"（带前导零 → 非法 JSON 数字），统一成十进制整数
HTTP_CODE_JSON=0
case "$HTTP_CODE" in
  ''|*[!0-9]*) ;;
  *) HTTP_CODE_JSON=$((10#$HTTP_CODE)) ;;
esac

# ---------- 输出 ----------
if [ "$JSON" -eq 1 ]; then
  esc() { printf '%s' "${1//\"/\\\"}"; }
  cat <<EOF
{
  "transport": "$(esc "$TRANSPORT")",
  "local": {
    "status": "$(esc "$A_ST")",
    "status_label": "$(esc "$A_LABEL")",
    "region": "$(esc "$A_REGION")",
    "resolved_ip": "$(esc "$LOCAL_DNS_IP")",
    "unlock_type": "$(esc "$DNS_VERDICT")",
    "dns_detail": "$(esc "$DNS_DETAIL")",
    "dns_rewritten": $([ "$DNS_REWRITTEN" -eq 1 ] && echo true || echo false),
    "http_code": $HTTP_CODE_JSON,
    "html_size": $HTML_SIZE
  },
  "direct": {
    "ran": $([ -n "$B_ST" ] && echo true || echo false),
    "status": "$(esc "$B_ST")",
    "status_label": "$(esc "$B_LABEL")",
    "region": "$(esc "$B_REGION")",
    "doh": "$(esc "$DOH_USED")",
    "egress_ip": "$(esc "$EGRESS_IP")",
    "egress_loc": "$(esc "$EGRESS_LOC")",
    "note": "$(esc "$B_NOTE")"
  },
  "ip_version": $IP_VER,
  "proxy": "$(esc "$PROXY")",
  "verdict": "$(esc "$VERDICT")"
}
EOF
  return 0
fi

echo
echo "${C_B}Google 地区定位${C_N}  (IPv$IP_VER)"
loc_line() {             # loc_line <标签> <地区> <状态文案> <未执行原因>
  local label="$1" region="$2" st_label="$3" note="$4" reason
  if [ -n "$region" ]; then
    printf '  %-9s : %s%s%s\n' "$label" "$C_G" "$region" "$C_N"
  elif [ -n "$note" ]; then
    printf '  %-9s : %s未执行%s（%s）\n' "$label" "$C_Y" "$C_N" "$note"
  else
    case "$st_label" in
      解锁|有地区信号|"该地区不提供 Premium"|"被重定向至 google.cn") reason="页面未返回地区字段" ;;
      "") reason="未知原因" ;;
      *)   reason="$st_label" ;;
    esac
    printf '  %-9s : %s获取失败%s（%s）\n' "$label" "$C_R" "$C_N" "$reason"
  fi
}
loc_line "Local DNS" "$A_REGION" "$A_LABEL" ""
loc_line "DoH" "$B_REGION" "$B_LABEL" "$B_NOTE"
echo
}

if [ "$DUAL" -eq 1 ]; then
  if [ "$JSON" -eq 1 ]; then
    JSON4=$(mktemp "$TMPDIR_D/yt-locate-json.XXXXXX.4") || exit 2
    JSON6=$(mktemp "$TMPDIR_D/yt-locate-json.XXXXXX.6") || exit 2
    LOCATE_RAW_SUFFIX=".v4"; probe_family 4 > "$JSON4"
    LOCATE_RAW_SUFFIX=".v6"; probe_family 6 > "$JSON6"
    printf '{\n  "ipv4": %s,\n  "ipv6": %s\n}\n' "$(cat "$JSON4")" "$(cat "$JSON6")"
    exit 0
  fi
  LOCATE_RAW_SUFFIX=".v4"; probe_family 4
  LOCATE_RAW_SUFFIX=".v6"; probe_family 6
  exit 0
fi

LOCATE_RAW_SUFFIX=""
probe_family "$IP_VER"
