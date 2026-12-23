#!/usr/bin/env bash
# =============================================================================
# meta-locate.sh  —  检测 Meta 侧的地区归属（Instagram SSR + Meta 法律页地理重定向，双通道对照）
#
# 信号来源（实测出来的，不是猜的）：
#   1) https://www.instagram.com/ —— SSR 首屏 JSON 里的 PolarisSiteData.country_code：
#      ["PolarisSiteData",[],{"country_code":"SG","device_id":"...",...},7365]
#      Facebook 用的是同一套框架，但该字段恒为 null；Threads / WhatsApp 干脆
#      没有这个字段。所以不作 FB/Threads 探测。
#   2) https://www.meta.com/legal/ —— Meta 官网法律页的地理重定向，必须带浏览器
#      Sec-Fetch-* 头（sec-fetch-dest: document / sec-fetch-mode: navigate /
#      sec-fetch-site: none），否则返回 HTTP 400 且无 Location；带上后返回 302，
#      Location: https://www.meta.com/<cc>/legal/，<cc> 即出口 IP 所在国家（小写 2 位字母）。
#      本地化路径（如 /en-gb/legal/）同理，地区码恒为域名之后的第一段路径。
#
# 双通道（同 google-locate.sh 的思路）：
#   通道 A「本地解析」：系统 DNS 请求 —— DNS 解锁生效时走中继，地区=解锁商出口国
#   通道 B「直连」    ：DoH 取真实 IP 后直连 —— 地区=本机真实归属
#
# 依赖：curl 或 wget 任一（自动选择）；解析用 dig/nslookup/getent 任一。
#       wget 模式下通道 B 需可写 /etc/hosts（即 root）；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。
#
# 用法：
#   ./meta-locate.sh               # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
#                                  #   只有一种时只测那一种；都没有时回退 IPv4
#   ./meta-locate.sh -N            # 只测通道 A
#   ./meta-locate.sh -D https://dns.google/resolve   # 指定 DoH
#   ./meta-locate.sh -6            # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
#   ./meta-locate.sh -x http://127.0.0.1:8080        # 走 HTTP 代理
#   ./meta-locate.sh -j            # JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
#   ./meta-locate.sh -r            # 保留 HTML 到 ./meta-instagram.{local,direct}.html
#                                  #   v4/v6 都测时文件名加 .v4/.v6：./meta-instagram.local.v4.html
#   ./meta-locate.sh -i page.html  # 离线分析已保存的 Instagram 首页；此时只分析该文件，
#                                  #   不发起 Meta 法律页探测（加 -a 可强制两路在线探测）
# =============================================================================

set -uo pipefail

IP_VER=4
IP_VER_SET=0
PROXY=""
JSON=0
RAW=0
TIMEOUT=20
IN_HTML=""
MODE_DIRECT="always"
EXPLICIT_A=0
DOH_URL=""
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
# 调试/测试用：强制检测结果（"4" / "6" / "4 6"），非空时覆盖自动检测
LOCATE_FAMILY_OVERRIDE="${LOCATE_FAMILY_OVERRIDE:-}"

IG_URL="https://www.instagram.com/"
META_LEGAL_URL="https://www.meta.com/legal/"
# 目标站点请求节流：相邻两次目标请求之间至少间隔 REQUEST_INTERVAL 秒（DoH / trace 不计）
REQUEST_INTERVAL="${REQUEST_INTERVAL:-0.5}"
LAST_TARGET_END=0

# 用法文本（-h）。与文件头部注释保持同步：改一处必须同步另一处
usage() {
  cat <<'USAGE'
=============================================================================
meta-locate.sh  —  检测 Meta 侧的地区归属（Instagram SSR + Meta 法律页地理重定向，双通道对照）

信号来源（实测出来的，不是猜的）：
  1) https://www.instagram.com/ —— SSR 首屏 JSON 里的 PolarisSiteData.country_code：
     ["PolarisSiteData",[],{"country_code":"SG","device_id":"...",...},7365]
     Facebook 用的是同一套框架，但该字段恒为 null；Threads / WhatsApp 干脆
     没有这个字段。所以不作 FB/Threads 探测。
  2) https://www.meta.com/legal/ —— Meta 官网法律页的地理重定向，必须带浏览器
     Sec-Fetch-* 头（sec-fetch-dest: document / sec-fetch-mode: navigate /
     sec-fetch-site: none），否则返回 HTTP 400 且无 Location；带上后返回 302，
     Location: https://www.meta.com/<cc>/legal/，<cc> 即出口 IP 所在国家（小写 2 位字母）。
     本地化路径（如 /en-gb/legal/）同理，地区码恒为域名之后的第一段路径。

双通道（同 google-locate.sh 的思路）：
  通道 A「本地解析」：系统 DNS 请求 —— DNS 解锁生效时走中继，地区=解锁商出口国
  通道 B「直连」    ：DoH 取真实 IP 后直连 —— 地区=本机真实归属

依赖：curl 或 wget 任一（自动选择）；解析用 dig/nslookup/getent 任一。
      wget 模式下通道 B 需可写 /etc/hosts（即 root）；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。

用法：
  ./meta-locate.sh               # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
                                 #   只有一种时只测那一种；都没有时回退 IPv4
  ./meta-locate.sh -N            # 只测通道 A
  ./meta-locate.sh -D https://dns.google/resolve   # 指定 DoH
  ./meta-locate.sh -6            # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
  ./meta-locate.sh -x http://127.0.0.1:8080        # 走 HTTP 代理
  ./meta-locate.sh -j            # JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
  ./meta-locate.sh -r            # 保留 HTML 到 ./meta-instagram.{local,direct}.html
                                 #   v4/v6 都测时文件名加 .v4/.v6：./meta-instagram.local.v4.html
  ./meta-locate.sh -i page.html  # 离线分析已保存的 Instagram 首页；此时只分析该文件，
                                 #   不发起 Meta 法律页探测（加 -a 可强制两路在线探测）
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

if [ -t 1 ] && [ "$JSON" -eq 0 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'
  C_B=$'\033[1m';  C_N=$'\033[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_N=""
fi

# ---------- 传输层 ----------
HAVE_CURL=0; HAVE_WGET=0; WGET_BUSYBOX=0
command -v curl >/dev/null 2>&1 && HAVE_CURL=1
if command -v wget >/dev/null 2>&1; then
  HAVE_WGET=1
  wget --help 2>&1 | grep -qi 'gnu wget' || WGET_BUSYBOX=1
fi
if [ "$HAVE_CURL" -eq 0 ] && [ "$HAVE_WGET" -eq 0 ]; then
  echo "错误：需要 curl 或 wget 之一（apt install curl / apk add curl）" >&2
  exit 3
fi
if [ "$HAVE_CURL" -eq 1 ]; then TRANSPORT="curl"; else TRANSPORT="wget"; fi
# 调试/测试用：强制走 wget 分支（变量名沿用 google-locate.sh 的 YT_FORCE_WGET）
[ "${YT_FORCE_WGET:-0}" = "1" ] && HAVE_CURL=0 && TRANSPORT="wget"
if [ -n "$PROXY" ]; then
  export http_proxy="$PROXY" https_proxy="$PROXY"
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
# Instagram 对裸请求会返 400 或只给一段登录墙，下面是拿到 SSR 首屏所需的最小头集
H_ACCEPT="text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"
H_LANG="en-US,en;q=0.9"

TMPDIR_D="${TMPDIR:-/tmp}"
HTML1="$(mktemp "$TMPDIR_D/meta-locate.XXXXXX.1.html")"
HTML2="$(mktemp "$TMPDIR_D/meta-locate.XXXXXX.2.html")"
HDR1="$(mktemp "$TMPDIR_D/meta-locate.XXXXXX.1.hdr")"
HDR2="$(mktemp "$TMPDIR_D/meta-locate.XXXXXX.2.hdr")"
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
cleanup() { hosts_override_off; rm -f "$HTML1" "$HTML2" "$HDR1" "$HDR2" ${JSON4:+"$JSON4"} ${JSON6:+"$JSON6"} ${HOSTS_BAK:+"$HOSTS_BAK"}; }
trap cleanup EXIT INT TERM

LAST_RC=0
LAST_CODE=0
MIN_SIZE=2000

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

fetch_html() {           # fetch_html <url> <输出文件> [curl 额外参数...]
  local url="$1" out="$2"; shift 2
  throttle_target_request
  LAST_CODE=0
  if [ "$HAVE_CURL" -eq 1 ]; then
    LAST_CODE=$(curl "${CURL_OPTS[@]}" "$@" -o "$out" -w '%{http_code}' \
      -A "$UA" -H "Accept: $H_ACCEPT" -H "Accept-Language: $H_LANG" \
      -H 'sec-fetch-dest: document' -H 'sec-fetch-mode: navigate' \
      -H 'sec-fetch-site: none' -H 'upgrade-insecure-requests: 1' "$url" 2>/dev/null)
    LAST_RC=$?
    LAST_TARGET_END=$(date +%s.%N)
    return
  fi
  local w=( -O "$out" -T "$TIMEOUT" -U "$UA" --header="Accept: $H_ACCEPT"
            --header="Accept-Language: $H_LANG" --header="sec-fetch-mode: navigate" )
  [ "$WGET_BUSYBOX" -eq 0 ] && w+=( "-$IP_VER" )
  [ -n "$PROXY" ] && [ "$WGET_BUSYBOX" -eq 1 ] && w+=( -Y on )
  if [ "$WGET_BUSYBOX" -eq 1 ]; then
    wget -q "${w[@]}" "$url" 2>/dev/null; LAST_RC=$?
  else
    local err
    err=$(wget --no-verbose -S "${w[@]}" "$url" 2>&1); LAST_RC=$?
    LAST_CODE=$(printf '%s\n' "$err" | grep -o 'HTTP/[0-9.]* [0-9]\{3\}' | tail -1 | awk '{print $2}')
    [ -z "$LAST_CODE" ] && LAST_CODE=0
  fi
  LAST_TARGET_END=$(date +%s.%N)
}

# 取 HTTP 响应头（不跟随重定向），供法律页 302 探测用
# fetch_redirect_headers <url> <输出文件> [curl 额外参数...]
fetch_redirect_headers() {
  local url="$1" out="$2"; shift 2
  throttle_target_request
  LAST_CODE=0
  if [ "$HAVE_CURL" -eq 1 ]; then
    : > "$out" 2>/dev/null
    # CURL_OPTS 带 -sSL，这里用 --max-redirs 0 覆盖 -L，只取首个 302 的 Location
    LAST_CODE=$(curl "${CURL_OPTS[@]}" "$@" --max-redirs 0 -D "$out" -o /dev/null -w '%{http_code}' \
      -A "$UA" -H "Accept: $H_ACCEPT" -H "Accept-Language: $H_LANG" \
      -H 'sec-fetch-dest: document' -H 'sec-fetch-mode: navigate' \
      -H 'sec-fetch-site: none' -H 'upgrade-insecure-requests: 1' "$url" 2>/dev/null)
    LAST_RC=$?
    # 代理/网络层失败时 curl 可能打印 000（非法 JSON 数字），统一成 0
    [ "$LAST_CODE" = "000" ] && LAST_CODE=0
    LAST_TARGET_END=$(date +%s.%N)
    return
  fi
  local w=( --max-redirect=0 -O "$out" -T "$TIMEOUT" -U "$UA"
            --header="Accept: $H_ACCEPT" --header="Accept-Language: $H_LANG"
            --header="sec-fetch-dest: document" --header="sec-fetch-mode: navigate"
            --header="sec-fetch-site: none" )
  [ "$WGET_BUSYBOX" -eq 0 ] && w+=( "-$IP_VER" )
  [ -n "$PROXY" ] && [ "$WGET_BUSYBOX" -eq 1 ] && w+=( -Y on )
  local err
  if [ "$WGET_BUSYBOX" -eq 1 ]; then
    err=$(wget -q -S "${w[@]}" "$url" 2>&1); LAST_RC=$?
  else
    err=$(wget --no-verbose -S "${w[@]}" "$url" 2>&1); LAST_RC=$?
  fi
  # -S 把响应头打印到 stderr；GNU wget 与 busybox wget 都从此处提取 Location/HTTP 码
  printf '%s\n' "$err" | grep -iE '^(  )?(HTTP/|Location:)' > "$out" 2>/dev/null
  LAST_CODE=$(printf '%s\n' "$err" | grep -o 'HTTP/[0-9.]* [0-9]\{3\}' | tail -1 | awk '{print $2}')
  [ -z "$LAST_CODE" ] && LAST_CODE=0
  LAST_TARGET_END=$(date +%s.%N)
}

http_get() {             # http_get <url> ["Header: value"...] → 正文
  local url="$1"; shift
  local h=() x
  if [ "$HAVE_CURL" -eq 1 ]; then
    for x in "$@"; do h+=( -H "$x" ); done
    curl -s --max-time 10 "${h[@]}" "$url" 2>/dev/null
  else
    for x in "$@"; do h+=( --header="$x" ); done
    wget -q -T 10 -O - "${h[@]}" "$url" 2>/dev/null
  fi
}

# ---------- 从 Instagram 首页提取地区 ----------
# 只认 SSR blob 里 PolarisSiteData 的 country_code，不接受任何别的猜测
# country_code 为 null 时下面这条 grep 命中不了（要求恰好 2 个字母），结果自然是空
ig_region() {            # ig_region <file> → 打印 XX / 空
  local f="$1" v
  v=$(grep -o '"country_code":"[A-Za-z]\{2\}"' "$f" | tail -1 | sed 's/.*:"//; s/"$//')
  [ "$v" = "null" ] && v=""
  printf '%s' "$v"
}

classify_ig() {          # classify_ig <file> → ST / ST_LABEL / REGION
  local f="$1" size
  size=$(wc -c < "$f" 2>/dev/null | tr -d ' '); size=${size:-0}
  ST=""; ST_LABEL=""; REGION=""

  if [ "$LAST_RC" -ne 0 ] || [ "$size" -lt "$MIN_SIZE" ]; then
    ST="FAILED"; ST_LABEL="连接失败"; return
  fi
  case "$LAST_CODE" in
    429) ST="RATELIMIT"; ST_LABEL="被限流 (429)" ;;
    403) ST="BLOCKED";   ST_LABEL="被拒绝 (403)" ;;
    200|0) : ;;
    *)   [ "$LAST_CODE" -ge 400 ] 2>/dev/null && { ST="BLOCKED"; ST_LABEL="HTTP $LAST_CODE"; } ;;
  esac
  [ -n "$ST" ] && return

  if ! grep -q 'PolarisSiteData' "$f"; then
    ST="FAILED"; ST_LABEL="页面结构不识别（IG 可能改了渲染方式）"; return
  fi
  REGION=$(ig_region "$f")
  if [ -n "$REGION" ]; then
    ST="OK"; ST_LABEL="有地区信号"
  else
    ST="NOREGION"; ST_LABEL="页面正常但 country_code 为空"
  fi
}

# ---------- 从 Meta 法律页响应头提取地区 ----------
# 地区码恒为域名之后的第一段路径：/sg/legal/、/sg/en-gb/legal/ → SG
legal_region() {         # legal_region <headers文件> → 打印 XX / 空
  local loc
  loc=$(grep -i '^Location:' "$1" 2>/dev/null | tail -1 | sed 's/\r$//; s/^[Ll]ocation:[[:space:]]*//; s/[[:space:]]*$//')
  LEGAL_LOCATION="$loc"
  [ -n "$loc" ] || return 0
  # 只接受 https://www.meta.com/<2 位字母>/... 形式的 Location
  printf '%s' "$loc" | grep -Eiq '^https://www\.meta\.com/[A-Za-z]{2}(/|$)' || return 0
  printf '%s' "$loc" | sed -E 's#^https://www\.meta\.com/([A-Za-z]{2})(/|$).*#\1#' | tr '[:lower:]' '[:upper:]'
}

classify_legal() {       # classify_legal <headers文件> → ST / ST_LABEL / REGION / LEGAL_LOCATION
  local f="$1"
  ST=""; ST_LABEL=""; REGION=""; LEGAL_LOCATION=""
  if [ "$LAST_RC" -ne 0 ] && [ "$LAST_CODE" -eq 0 ]; then
    ST="FAILED"; ST_LABEL="连接失败"; return
  fi
  case "$LAST_CODE" in
    429) ST="RATELIMIT"; ST_LABEL="被限流 (429)" ;;
    403) ST="BLOCKED";   ST_LABEL="被拒绝 (403)" ;;
    200|0) : ;;
    *)   [ "$LAST_CODE" -ge 400 ] 2>/dev/null && { ST="BLOCKED"; ST_LABEL="HTTP $LAST_CODE"; } ;;
  esac
  [ -n "$ST" ] && return

  # legal_region 在子 shell 里同时设置 LEGAL_LOCATION，用临时文件把它带回来
  REGION=$(legal_region "$f")
  [ -n "$LEGAL_LOCATION" ] || LEGAL_LOCATION=$(grep -i '^Location:' "$f" 2>/dev/null \
    | tail -1 | sed 's/\r$//; s/^[Ll]ocation:[[:space:]]*//; s/[[:space:]]*$//')
  if [ -n "$REGION" ]; then
    ST="OK"; ST_LABEL="有地区信号"
  else
    ST="NOREGION"; ST_LABEL="302 无有效 Location 地区码"
  fi
}

probe_family() {         # probe_family <4|6>
  IP_VER="$1"
  CURL_OPTS=(-sSL --max-time "$TIMEOUT" "-$IP_VER")
  [ -n "$PROXY" ] && CURL_OPTS+=(--proxy "$PROXY")
  # 两族共用临时文件：清空，避免上一次的内容让失败的一族报出旧 html_size
  : > "$HTML1" 2>/dev/null
  : > "$HTML2" 2>/dev/null
  : > "$HDR1" 2>/dev/null
  : > "$HDR2" 2>/dev/null
  AL_ST=""; AL_LABEL=""; AL_REGION=""; AL_CODE=0; AL_LOCATION=""; AL_NOTE=""
  BL_ST=""; BL_LABEL=""; BL_REGION=""; BL_CODE=0; BL_LOCATION=""; BL_NOTE=""
  # 离线 -i 模式只分析给定文件，不主动发 Meta 法律页请求；-a 可强制在线探测
  LEGAL_OFFLINE=0
  [ -n "$IN_HTML" ] && [ "$EXPLICIT_A" -eq 0 ] && LEGAL_OFFLINE=1

# ---------- 通道 A：本地解析 ----------
if [ -n "$IN_HTML" ]; then
  [ -r "$IN_HTML" ] || { echo "读不到文件: $IN_HTML" >&2; exit 2; }
  cp "$IN_HTML" "$HTML1" 2>/dev/null || exit 2
  LAST_RC=0; LAST_CODE=200; MIN_SIZE=0
else
  fetch_html "$IG_URL" "$HTML1"
fi
classify_ig "$HTML1"
A_ST="$ST"; A_LABEL="$ST_LABEL"; A_REGION="$REGION"
HTTP_CODE=$LAST_CODE
HTML_SIZE=$(wc -c < "$HTML1" 2>/dev/null | tr -d ' '); HTML_SIZE=${HTML_SIZE:-0}
[ "$RAW" -eq 1 ] && cp "$HTML1" "./meta-instagram.local${LOCATE_RAW_SUFFIX:-}.html" 2>/dev/null

# ---------- 通道 A：Meta 法律页地理重定向 ----------
if [ "$LEGAL_OFFLINE" -eq 1 ]; then
  AL_NOTE="离线分析模式，跳过 Meta 法律页探测（加 -a 可强制）"
else
  fetch_redirect_headers "$META_LEGAL_URL" "$HDR1"
  classify_legal "$HDR1"
  AL_ST="$ST"; AL_LABEL="$ST_LABEL"; AL_REGION="$REGION"; AL_LOCATION="$LEGAL_LOCATION"
  AL_CODE=$LAST_CODE
fi

# ---------- 本地解析是否被改写 ----------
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

LOCAL_DNS_IP=$(resolve_host www.instagram.com)
DNS_VERDICT=""; DNS_DETAIL=""
if [ -z "$LOCAL_DNS_IP" ]; then
  DNS_VERDICT="UNKNOWN"; DNS_DETAIL="DNS 解析失败"
elif [ "$IP_VER" -eq 6 ]; then
  if is_private_v6 "$LOCAL_DNS_IP"; then
    DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到内网 IPv6 $LOCAL_DNS_IP"
  else
    DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $LOCAL_DNS_IP"
  fi
elif is_private_v4 "$LOCAL_DNS_IP"; then
  DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到非公网 IP $LOCAL_DNS_IP（DNS 解锁 / fake-ip）"
else
  DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $LOCAL_DNS_IP"
fi
WILD_IP=$(resolve_host "test$RANDOM$RANDOM.www.instagram.com")
[ -n "$WILD_IP" ] && { DNS_VERDICT="VIADNS"; DNS_DETAIL="$DNS_DETAIL；通配符 DNS 应答 $WILD_IP"; }

# ---------- 通道 B：DoH 直连 ----------
B_ST=""; B_LABEL=""; B_REGION=""; B_NOTE=""; EGRESS_IP=""; EGRESS_LOC=""
DOH_USED=""; REAL_IP=""; DOH_SET=""; DNS_REWRITTEN=0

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
    ips=$(printf '%s' "$out" | grep -o '"data": *"[0-9a-fA-F.:]*"' | sed 's/.*"\([0-9a-fA-F.:]*\)"$/\1/')
    if [ -n "$ips" ]; then printf '%s\n' "$ips"; return 0; fi
  done < <(doh_endpoints)
  return 1
}

hosts_override_on() {    # hosts_override_on <ip> —— 临时把域名钉到指定 IP
  local ip="$1"
  [ -w "$HOSTS_FILE" ] || return 1
  HOSTS_BAK=$(mktemp "$TMPDIR_D/meta-hosts.XXXXXX") || return 1
  cp "$HOSTS_FILE" "$HOSTS_BAK" 2>/dev/null || return 1
  printf '\n# meta-locate.sh temporary\n%s www.instagram.com www.meta.com\n' "$ip" >> "$HOSTS_FILE" 2>/dev/null || return 1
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
  # B0. 取官方解析集，用于判断本地解析是否被改写
  DOH_SET=$(doh_answers www.instagram.com "$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)")
  REAL_IP=$(printf '%s' "$DOH_SET" | head -1)
  if [ -n "$LOCAL_DNS_IP" ] && [ -n "$DOH_SET" ]; then
    printf '%s\n' "$DOH_SET" | grep -qxF "$LOCAL_DNS_IP" || DNS_REWRITTEN=1
  fi

  # B1/B2 的 DoH 固定解析参数（Instagram 与 Meta 法律页共用同一份解析集）
  DOH_LEGAL_IP=""
  if [ "$HAVE_CURL" -eq 1 ]; then
    # B1. curl 自带 DoH：整条重定向链都走 DoH
    # 默认值与重试值都从 doh_endpoints 取前两条（mapfile 逐行读，方括号不当 glob）
    mapfile -t DOH_EPS < <(doh_endpoints)
    DOH_TRY="${DOH_EPS[0]:-}"
    DOH_RETRY="${DOH_EPS[1]:-}"
    fetch_html "$IG_URL" "$HTML2" --doh-url "$DOH_TRY"
    if [ "$LAST_RC" -ne 0 ] && [ -z "$DOH_URL" ] && [ -n "$DOH_RETRY" ]; then
      DOH_TRY="$DOH_RETRY"
      fetch_html "$IG_URL" "$HTML2" --doh-url "$DOH_TRY"
    fi
    if [ "$LAST_RC" -eq 0 ]; then
      DOH_USED="$DOH_TRY"
      DOH_LEGAL_OPT=(--doh-url "$DOH_TRY")
    elif [ -n "$REAL_IP" ]; then
      # B2. 退回手工 DoH 解析 + --resolve 固定解析
      # v6 字面量 curl 要求方括号包裹：--resolve "host:443:[ip]"；v4 保持原样
      DOH_USED="manual-doh → $REAL_IP"
      case "$REAL_IP" in
        *:*) RESOLVE_ARG="www.instagram.com:443:[${REAL_IP}]" ;;
        *)   RESOLVE_ARG="www.instagram.com:443:${REAL_IP}" ;;
      esac
      fetch_html "$IG_URL" "$HTML2" --resolve "$RESOLVE_ARG"
      # 法律页的 www.meta.com 单独取官方解析集，避免把 IG 的 IP 钉到 meta.com
      DOH_LEGAL_IP=$(doh_answers www.meta.com "$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)" | head -1)
      case "$DOH_LEGAL_IP" in
        *:*) DOH_LEGAL_OPT=(--resolve "www.meta.com:443:[${DOH_LEGAL_IP}]") ;;
        *)   [ -n "$DOH_LEGAL_IP" ] && DOH_LEGAL_OPT=(--resolve "www.meta.com:443:${DOH_LEGAL_IP}") ;;
      esac
    fi
  else
    # B1'. wget 没有 --resolve / --doh-url，只能临时改 hosts 固定解析
    if [ -n "$REAL_IP" ] && hosts_override_on "$REAL_IP"; then
      DOH_USED="wget + $HOSTS_FILE 临时覆盖 → $REAL_IP"
      fetch_html "$IG_URL" "$HTML2"
      DOH_LEGAL_IP=$(doh_answers www.meta.com "$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)" | head -1)
      [ -n "$DOH_LEGAL_IP" ] && printf '%s www.meta.com\n' "$DOH_LEGAL_IP" >> "$HOSTS_FILE" 2>/dev/null
      fetch_redirect_headers "$META_LEGAL_URL" "$HDR2"
      classify_legal "$HDR2"
      BL_ST="$ST"; BL_LABEL="$ST_LABEL"; BL_REGION="$REGION"; BL_LOCATION="$LEGAL_LOCATION"
      BL_CODE=$LAST_CODE
      hosts_override_off
    elif [ -z "$REAL_IP" ]; then
      B_NOTE="DoH 解析失败，无法直连"
    else
      B_NOTE="$HOSTS_FILE 不可写（需 root），wget 无法固定解析结果；装 curl 可启用通道 B"
    fi
  fi

  if [ -n "$DOH_USED" ]; then
    # 通道 B 的 Meta 法律页探测：curl 走与 IG 相同的 DoH/--resolve 参数
    if [ "$HAVE_CURL" -eq 1 ]; then
      fetch_redirect_headers "$META_LEGAL_URL" "$HDR2" "${DOH_LEGAL_OPT[@]}"
      classify_legal "$HDR2"
      BL_ST="$ST"; BL_LABEL="$ST_LABEL"; BL_REGION="$REGION"; BL_LOCATION="$LEGAL_LOCATION"
      BL_CODE=$LAST_CODE
    fi
    classify_ig "$HTML2"
    B_ST="$ST"; B_LABEL="$ST_LABEL"; B_REGION="$REGION"
    [ "$RAW" -eq 1 ] && cp "$HTML2" "./meta-instagram.direct${LOCATE_RAW_SUFFIX:-}.html" 2>/dev/null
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
      DNS_VERDICT="VIADNS"; DNS_DETAIL="$DNS_DETAIL；本地解析 $LOCAL_DNS_IP 不在官方解析集内"
    fi
  fi
fi

# 通道 B 被跳过时，它下面的 Meta 法律页探测同样未执行，沿用同一原因
[ -n "$B_NOTE" ] && BL_NOTE="$B_NOTE"

# ---------- 结论 ----------
VERDICT=""
if [ -n "$B_ST" ]; then
  if [ -z "$B_REGION" ] && [ -z "$A_REGION" ]; then
    VERDICT="两路都没拿到地区信号（通道 A ${A_LABEL} / 通道 B ${B_LABEL}）"
  elif [ -z "$B_REGION" ]; then
    VERDICT="本地解析给出 ${A_REGION}，但直连拿不到地区（通道 B ${B_LABEL}）——无法确认真实归属"
  elif [ -z "$A_REGION" ]; then
    VERDICT="直连地区 ${B_REGION}；本地解析无地区信号"
  elif [ "$A_REGION" != "$B_REGION" ]; then
    VERDICT="本机真实地区 ${B_REGION}；本地解析把 Instagram 出口伪装成 ${A_REGION}"
  elif [ "$DNS_VERDICT" = "VIADNS" ]; then
    VERDICT="本地解析已被改写（fake-ip / 通配符），但两路出口地区都是 ${B_REGION}"
  else
    VERDICT="两路地区一致（${B_REGION}）—— 本地解析未改写出口归属"
  fi
  if [ -n "$EGRESS_LOC" ] && [ -n "$B_REGION" ] && [ "$EGRESS_LOC" != "$B_REGION" ]; then
    VERDICT="$VERDICT（注：Cloudflare 看到出口在 ${EGRESS_LOC}）"
  fi
fi

# curl 连接失败时会给出 "000"（带前导零 → 非法 JSON 数字），统一成十进制整数
json_code() {            # json_code <http_code> → 十进制整数（非法/空 → 0）
  local c="$1"
  case "$c" in
    ''|*[!0-9]*) printf '0' ;;
    *) printf '%d' "$((10#$c))" ;;
  esac
}
HTTP_CODE_JSON=$(json_code "$HTTP_CODE")
AL_CODE_JSON=$(json_code "$AL_CODE")
BL_CODE_JSON=$(json_code "$BL_CODE")

# ---------- 输出 ----------
if [ "$JSON" -eq 1 ]; then
  esc() { printf '%s' "${1//\"/\\\"}"; }
  cat <<EOF
{
  "transport": "$(esc "$TRANSPORT")",
  "local": {
    "url": "$(esc "$IG_URL")",
    "status": "$(esc "$A_ST")",
    "status_label": "$(esc "$A_LABEL")",
    "region": "$(esc "$A_REGION")",
    "resolved_ip": "$(esc "$LOCAL_DNS_IP")",
    "unlock_type": "$(esc "$DNS_VERDICT")",
    "dns_detail": "$(esc "$DNS_DETAIL")",
    "dns_rewritten": $([ "$DNS_REWRITTEN" -eq 1 ] && echo true || echo false),
    "http_code": $HTTP_CODE_JSON
  },
  "local_meta_legal": {
    "url": "$(esc "$META_LEGAL_URL")",
    "ran": $([ -z "$AL_NOTE" ] && echo true || echo false),
    "status": "$(esc "$AL_ST")",
    "status_label": "$(esc "$AL_LABEL")",
    "region": "$(esc "$AL_REGION")",
    "http_code": $AL_CODE_JSON,
    "location": "$(esc "$AL_LOCATION")",
    "note": "$(esc "$AL_NOTE")"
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
  "direct_meta_legal": {
    "url": "$(esc "$META_LEGAL_URL")",
    "ran": $([ -n "$DOH_USED" ] && echo true || echo false),
    "status": "$(esc "$BL_ST")",
    "status_label": "$(esc "$BL_LABEL")",
    "region": "$(esc "$BL_REGION")",
    "http_code": $BL_CODE_JSON,
    "location": "$(esc "$BL_LOCATION")",
    "note": "$(esc "$BL_NOTE")"
  },
  "ip_version": $IP_VER,
  "proxy": "$(esc "$PROXY")",
  "verdict": "$(esc "$VERDICT")"
}
EOF
  return 0
fi

echo
echo "${C_B}Meta 地区定位${C_N}  (IPv$IP_VER)"
loc_line() {             # loc_line <标签> <地区> <状态文案> <未执行原因> [所用 URL]
  local label="$1" region="$2" st_label="$3" note="$4" url="${5:-}" reason
  if [ -n "$region" ]; then
    printf '  %-16s : %s%s%s  [%s]\n' "$label" "$C_G" "$region" "$C_N" "$url"
  elif [ -n "$note" ]; then
    printf '  %-16s : %s未执行%s（%s）  [%s]\n' "$label" "$C_Y" "$C_N" "$note" "$url"
  else
    case "$st_label" in
      解锁|有地区信号|"该地区不提供 Premium"|"被重定向至 google.cn") reason="页面未返回地区字段" ;;
      "") reason="未知原因" ;;
      *)   reason="$st_label" ;;
    esac
    printf '  %-16s : %s获取失败%s（%s）  [%s]\n' "$label" "$C_R" "$C_N" "$reason" "$url"
  fi
}
loc_line "Local DNS / IG" "$A_REGION" "$A_LABEL" "" "$IG_URL"
loc_line "Local DNS / Meta" "$AL_REGION" "$AL_LABEL" "$AL_NOTE" "$META_LEGAL_URL"
loc_line "DoH / IG" "$B_REGION" "$B_LABEL" "$B_NOTE" "$IG_URL"
loc_line "DoH / Meta" "$BL_REGION" "$BL_LABEL" "$BL_NOTE" "$META_LEGAL_URL"
echo
}

if [ "$DUAL" -eq 1 ]; then
  if [ "$JSON" -eq 1 ]; then
    JSON4=$(mktemp "$TMPDIR_D/meta-locate-json.XXXXXX.4") || exit 2
    JSON6=$(mktemp "$TMPDIR_D/meta-locate-json.XXXXXX.6") || exit 2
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
