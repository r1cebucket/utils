#!/usr/bin/env bash
set -uo pipefail
# 警告：本文件由 build.sh 自动生成，请勿直接编辑；请修改 src/locate 下的模块后重新构建。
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
#!/usr/bin/env bash
# 公共网络层：curl/wget 传输适配、公网协议族探测、DNS 解析、DoH 解析、
# 目标请求限速、临时 hosts 覆盖。由 locate 入口脚本 source。
#
# 调用方须定义：IP_VER PROXY TIMEOUT DOH_URL HOSTS_FILE REQUEST_INTERVAL TMPDIR_D ALLOW_HOSTS_OVERRIDE
# 调用顺序：net_init（自动探测协议族之前，本模块设置 TRANSPORT）
#           → 业务探测（net_fetch / resolve_host / http_get / detect_family ...）
#           → EXIT 前 net_cleanup
# net_fetch 每次清空 outfile，并刷新 NET_RC / NET_CODE / NET_DOH / NET_NOTE / NET_IPS；
# NET_NOTE 非空表示跳过（未发起目标请求）。

NET_RC=0
NET_CODE=0
NET_DOH=""
NET_NOTE=""
NET_IPS=""

NET_CURL=0
NET_WGET=0
NET_WGET_BUSYBOX=0
NET_WGET_SUPPORT_S=0
NET_WGET_SUPPORT_MAX_REDIRECT=0
NET_LAST_TARGET_END=0
NET_HOSTS_ADDED=0
NET_HOSTS_BAK=""
NET_HOSTS_BLOCKED=0

# 传输参数（每次 net_fetch 按当前 IP_VER / PROXY / TIMEOUT 重建）
NET_DOPT=()
NET_WOPT=()
NET_WV=()
NET_WL=()
NET_CURL_H=()
NET_WGET_H=()
NET_UA=""
NET_DIRECT=0
NET_UPSTREAM=""
NET_SELECTED=""
NET_RETRY=""
NET_HOST=""
NET_URL=""
NET_KIND=""
NET_OUT=""
NET_RESOLVE_ARG=""
NET_DOH_FIRST=""

net_init() {
  local wget_help
  NET_CURL=0; NET_WGET=0; NET_WGET_BUSYBOX=0; NET_WGET_SUPPORT_S=0
  NET_WGET_SUPPORT_MAX_REDIRECT=0
  if command -v curl >/dev/null 2>&1; then NET_CURL=1; fi
  if command -v wget >/dev/null 2>&1; then
    NET_WGET=1
    # 先完整缓存 --help 再匹配：pipefail 下直接管道给 grep -q 会因 grep 提前退出
    # 让 wget 收到 SIGPIPE，从而把 GNU wget 误判成 busybox
    wget_help=$(wget --help 2>&1) || :
    # GNU wget 的 --help 首行含 "GNU Wget"；busybox wget 没有 --version，只吐 usage
    if ! grep -qi 'gnu wget' <<< "$wget_help"; then NET_WGET_BUSYBOX=1; fi
    # busybox 的 -S / --max-redirect 随编译选项变化；两者缺一都无法安全读取
    # 302 首跳响应头（不禁跳转会把重定向后的 200 页面当成 302）
    if [ "$NET_WGET_BUSYBOX" -eq 1 ]; then
      if grep -qE '^[[:space:]]*-S[[:space:]]' <<< "$wget_help"; then NET_WGET_SUPPORT_S=1; fi
      if grep -q -- '--max-redirect' <<< "$wget_help"; then NET_WGET_SUPPORT_MAX_REDIRECT=1; fi
    else
      NET_WGET_SUPPORT_S=1
      NET_WGET_SUPPORT_MAX_REDIRECT=1
    fi
  fi
  if [ "$NET_CURL" -eq 0 ] && [ "$NET_WGET" -eq 0 ]; then
    echo "错误：需要 curl 或 wget 之一（apt install curl / apk add curl）" >&2
    return 3
  fi
  if [ "$NET_CURL" -eq 1 ]; then TRANSPORT="curl"; else TRANSPORT="wget"; fi
  # 调试/测试用：YT_FORCE_WGET=1 强制走 wget 分支
  if [ "${YT_FORCE_WGET:-0}" = "1" ]; then
    if [ "$NET_WGET" -eq 0 ]; then
      echo "错误：未安装 wget，无法强制使用 wget" >&2
      return 3
    fi
    NET_CURL=0; TRANSPORT="wget"
  fi
  if [ -n "$PROXY" ]; then
    export http_proxy="$PROXY" https_proxy="$PROXY"
    case "$PROXY" in
      socks*) if [ "$NET_CURL" -eq 0 ]; then echo "错误：wget 不支持 socks 代理，请安装 curl" >&2; return 3; fi ;;
    esac
  fi
  : "${IP_VER:=4}"
  case "$IP_VER" in
    4|6) ;;
    *) echo "错误：IP_VER 必须为 4 或 6" >&2; return 3 ;;
  esac
  : "${TIMEOUT:=10}"
  : "${DOH_URL:=}"
  : "${REQUEST_INTERVAL:=0.5}"
  : "${HOSTS_FILE:=/etc/hosts}"
  : "${TMPDIR_D:=${TMPDIR:-/tmp}}"
  return 0
}

is_private_v4() {
  case "${1:-}" in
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
  local fam="${1:-4}" url ip
  if [ "$fam" -eq 6 ]; then
    url="https://[2606:4700:4700::1111]/cdn-cgi/trace"
  else
    url="https://1.1.1.1/cdn-cgi/trace"
  fi
  if [ "$NET_CURL" -eq 1 ]; then
    ip=$(curl -s --max-time 5 "-$fam" "$url" 2>/dev/null | sed -n 's/^ip=//p' | head -1) || :
  elif [ "$NET_WGET_BUSYBOX" -eq 0 ]; then
    ip=$(wget -q -T 5 "-$fam" -O - "$url" 2>/dev/null | sed -n 's/^ip=//p' | head -1) || :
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
  local fam="${1:-4}" a found=0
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
    if [ "$found" -eq 1 ]; then return 0; fi
  fi
  egress_family_present "$fam"
}

# 按当前 IP_VER 做本地解析：优先 dig，其次 nslookup，最后 getent
resolve_host() {          # resolve_host <host> → 打印首个地址
  [ $# -ge 1 ] && [ -n "$1" ] || return 1
  local host="$1" out="" qtype
  qtype="$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)"
  if command -v dig >/dev/null 2>&1; then
    # dig 的 -4/-6 是「仅用该版本传输 DNS 查询」，纯 v6 容器里 resolv.conf 常是
    # 127.0.0.11 / 127.0.0.53 这类 v4 stub，会直接失败；故空结果再不带版本重试一次
    out=$(dig +short "-$IP_VER" "$host" "$qtype" 2>/dev/null | grep -E '^[0-9a-fA-F:.]+$' | head -1) || :
    if [ -z "$out" ]; then
      out=$(dig +short "$host" "$qtype" 2>/dev/null | grep -E '^[0-9a-fA-F:.]+$' | head -1) || :
    fi
  fi
  if [ -z "$out" ] && command -v nslookup >/dev/null 2>&1; then
    out=$(nslookup "-type=$qtype" "$host" 2>/dev/null \
          | awk '/^Address: /{print $2}' | grep -E '^[0-9a-fA-F:.]+$' | head -1) || :
  fi
  if [ -z "$out" ] && command -v getent >/dev/null 2>&1; then
    out=$(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | grep -E '^[0-9a-fA-F:.]+$' \
          | { if [ "$IP_VER" -eq 6 ]; then grep ':'; else grep -v ':'; fi; } | head -1) || :
  fi
  printf '%s' "$out"
}

http_get() {              # http_get <url> ["Header: value"...] → 正文
  [ $# -ge 1 ] || return 1
  local url="$1"; shift
  local h=() x
  if [ "$NET_CURL" -eq 1 ]; then
    for x in "$@"; do h+=( -H "$x" ); done
    curl -s --max-time 10 "${h[@]}" "$url" 2>/dev/null || :
  else
    for x in "$@"; do h+=( --header="$x" ); done
    wget -q -T 10 -O - "${h[@]}" "$url" 2>/dev/null || :
  fi
}

# 目标站点请求节流：相邻两次目标请求之间至少间隔 REQUEST_INTERVAL 秒（DoH / trace 不计）
net_throttle() {
  local now wait
  now=$(date +%s.%N)
  if [ "$NET_LAST_TARGET_END" != "0" ]; then
    wait=$(awk -v i="$REQUEST_INTERVAL" -v e="$NET_LAST_TARGET_END" -v n="$now" \
      'BEGIN { d = i - (n - e); if (d > 0) printf "%.3f", d; else printf "0" }')
    if [ "$wait" != "0" ]; then sleep "$wait"; fi
  fi
  NET_LAST_TARGET_END=$(date +%s.%N)
}

net_do_params() {
  NET_DOPT=(-sSL --max-time "$TIMEOUT" "-$IP_VER")
  if [ -n "$PROXY" ]; then NET_DOPT+=(--proxy "$PROXY"); fi
}

# 按 kind 生成浏览器头（curl / wget 共用同一套值）
net_headers_for() {
  local accept="text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"
  local lang="en-US,en;q=0.9"
  # CONSENT 必带：欧盟出口不带它会返回 cookie 墙页，拿不到正文
  local cookie="YSC=BiCUU3-5Gdk; CONSENT=YES+cb.20220301-11-p0.en+FX+700; GPS=1; VISITOR_INFO1_LIVE=4VwPMkB7W5A; PREF=tz=Asia.Shanghai; _gcl_au=1.1.1809531354.1646633279"
  NET_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
  NET_CURL_H=(-A "$NET_UA")
  NET_WGET_H=(-U "$NET_UA")
  case "${1:-}" in
    youtube)
      NET_CURL_H+=(-H "Accept-Language: en" -b "$cookie")
      NET_WGET_H+=(--header="Accept-Language: en" --header="Cookie: $cookie")
      ;;
    instagram|legal)
      # legal 必须带全部 Sec-Fetch-*，否则法律页返回 400 且无 Location
      NET_CURL_H+=(-H "Accept: $accept" -H "Accept-Language: $lang" \
        -H 'sec-fetch-dest: document' -H 'sec-fetch-mode: navigate' \
        -H 'sec-fetch-site: none' -H 'upgrade-insecure-requests: 1')
      NET_WGET_H+=(--header="Accept: $accept" --header="Accept-Language: $lang" \
        --header='sec-fetch-dest: document' --header='sec-fetch-mode: navigate' \
        --header='sec-fetch-site: none' --header='upgrade-insecure-requests: 1')
      ;;
  esac
}

net_doh_endpoints() {     # → 每行一个 DoH 端点；与 curl --doh-url 共用一份，防漂移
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

net_doh_answers_for() {   # net_doh_answers_for <host> <A|AAAA> → NET_IPS（换行分隔）；失败返回 1
  [ $# -ge 2 ] || return 1
  local host="$1" typ="$2" ep out ips
  NET_IPS=""
  # 逐行读而不是词分割：v6 字面量里的方括号不能被当成 glob
  while IFS= read -r ep; do
    [ -n "$ep" ] || continue
    out=$(http_get "${ep}?name=${host}&type=${typ}" "accept: application/dns-json")
    [ -z "$out" ] && continue
    ips=$(printf '%s' "$out" | grep -o '"data": *"[0-9a-fA-F.:]*"' \
          | sed 's/.*"\([0-9a-fA-F.:]*\)"$/\1/') || :
    if [ -n "$ips" ]; then NET_IPS="$ips"; return 0; fi
  done < <(net_doh_endpoints)
  return 1
}

net_doh_answers() {       # net_doh_answers <host> → NET_IPS（按当前 IP_VER 选 A/AAAA）
  [ $# -ge 1 ] || return 1
  net_doh_answers_for "$1" "$([ "$IP_VER" -eq 6 ] && echo AAAA || echo A)"
}

net_family_of_ip() {      # net_family_of_ip <ip> → 4 / 6 / 空
  case "${1:-}" in
    *:*) printf '6' ;;
    *.*) printf '4' ;;
    *)   printf '' ;;
  esac
}

net_first_ip_of_family() { # net_first_ip_of_family <多行IP> <4|6> → 首个匹配协议族的地址
  [ $# -ge 2 ] || return 1
  local ip fam="$2"
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    [ "$(net_family_of_ip "$ip")" = "$fam" ] && { printf '%s' "$ip"; return 0; }
  done <<< "$1"
  return 1
}

# 按当前 IP_VER 从 DoH 结果集里挑出正确协议族的 IP；不同族时重新按 AAAA/A 解析
net_direct_ip() {         # net_direct_ip <host> → 设置 NET_DOH_FIRST；失败返回 1
  [ $# -ge 1 ] || return 1
  local host="$1" typ ips
  ips=$(net_first_ip_of_family "$NET_IPS" "$IP_VER") || ips=""
  if [ -z "$ips" ]; then
    [ "$IP_VER" -eq 6 ] && typ=AAAA || typ=A
    net_doh_answers_for "$host" "$typ" || return 1
  fi
  NET_DOH_FIRST=$(net_first_ip_of_family "$NET_IPS" "$IP_VER") || return 1
  return 0
}

net_resolve_arg() {       # net_resolve_arg <host> <ip> → 设置 NET_RESOLVE_ARG
  [ $# -ge 2 ] || return 1
  case "$2" in
    *:*) NET_RESOLVE_ARG="$1:443:[$2]" ;;   # v6 字面量 curl 要求方括号包裹
    *)   NET_RESOLVE_ARG="$1:443:$2" ;;
  esac
}

# ── 临时 hosts 覆盖：唯一恢复实现 ──────────────────────────────
# 成功才删备份；失败保留备份并置 NET_HOSTS_BLOCKED=1，阻止后续请求继续
net_hosts_override_off() {
  if [ "$NET_HOSTS_ADDED" -ne 1 ]; then return 0; fi
  if [ -n "$NET_HOSTS_BAK" ] && [ -r "$NET_HOSTS_BAK" ] &&
     cat "$NET_HOSTS_BAK" > "$HOSTS_FILE" 2>/dev/null; then
    rm -f "$NET_HOSTS_BAK" 2>/dev/null
    NET_HOSTS_BAK=""; NET_HOSTS_ADDED=0; NET_HOSTS_BLOCKED=0
    return 0
  fi
  NET_HOSTS_BLOCKED=1
  return 1
}

net_hosts_override_restore() { net_hosts_override_off; }  # 兼容旧名

# 从备份重建 hosts：只替换本模块写入的条目，不影响其它行；换 IP/域名时先恢复再追加
net_hosts_override_apply() {  # net_hosts_override_apply <ip> <host>...
  [ $# -ge 2 ] || return 1
  local ip="$1"; shift
  [ -w "$HOSTS_FILE" ] || return 1
  if [ "$NET_HOSTS_ADDED" -ne 1 ]; then
    NET_HOSTS_BAK=$(mktemp "$TMPDIR_D/locate-hosts.XXXXXX") || return 1
    if ! cp "$HOSTS_FILE" "$NET_HOSTS_BAK" 2>/dev/null; then
      rm -f "$NET_HOSTS_BAK" 2>/dev/null; NET_HOSTS_BAK=""
      return 1
    fi
    NET_HOSTS_ADDED=1
  fi
  if ! { cat "$NET_HOSTS_BAK"; printf '\n# locate network temporary\n%s %s\n' "$ip" "$*"; } > "$HOSTS_FILE" 2>/dev/null; then
    net_hosts_override_off   # 写失败立即尝试恢复；恢复也失败则保留备份并阻止继续
    return 1
  fi
  return 0
}

net_cleanup() { net_hosts_override_off; }

# ── 请求执行 ───────────────────────────────────────────────────
# curl 单次请求；NET_CODE 统一把 000 归零。
# -sSL 配合 --max-redirs 0 收到首跳 3xx（法律页 302）时 curl 以 rc47 退出，
# 归零以免被当成失败触发多次重试；响应头已由 -D 写入 NET_OUT。
net_curl_once() {         # net_curl_once <body|headers> [curl 额外参数...]
  [ $# -ge 1 ] || return 2
  local mode="$1"; shift
  net_throttle
  : > "$NET_OUT" 2>/dev/null
  if [ "$mode" = headers ]; then
    if NET_CODE=$(curl "$@" --max-redirs 0 -D "$NET_OUT" -o /dev/null -w '%{http_code}' \
      "${NET_CURL_H[@]}" "$NET_URL" 2>/dev/null); then NET_RC=0; else NET_RC=$?; fi
  else
    if NET_CODE=$(curl "$@" -o "$NET_OUT" -w '%{http_code}' \
      "${NET_CURL_H[@]}" "$NET_URL" 2>/dev/null); then NET_RC=0; else NET_RC=$?; fi
  fi
  if [ "$NET_CODE" = "000" ]; then NET_CODE=0; fi
  if [ "$mode" = headers ] && [ "$NET_RC" -eq 47 ]; then
    case "$NET_CODE" in 3[0-9][0-9]) NET_RC=0 ;; esac
  fi
  return 0
}

# curl 直连：先 --doh-url（含重试），失败再 --resolve 固定手工 DoH 结果，绝不退回本地解析。
# DoH 查询与 HTTP 请求是两条独立连接，JSON 解析为空不应禁掉 --doh-url 路径。
net_curl_direct() {       # net_curl_direct <body|headers> [curl 额外参数...]
  [ $# -ge 1 ] || return 2
  local mode="$1" real_ip; shift
  if [ -n "$NET_SELECTED" ]; then
    net_curl_once "$mode" "${NET_DOPT[@]}" "$@" --doh-url "$NET_SELECTED"
    if [ "$NET_RC" -ne 0 ] && [ -z "$DOH_URL" ] && [ -n "$NET_RETRY" ]; then
      net_curl_once "$mode" "${NET_DOPT[@]}" "$@" --doh-url "$NET_RETRY"
      if [ "$NET_RC" -eq 0 ]; then NET_SELECTED="$NET_RETRY"; fi
    fi
    if [ "$NET_RC" -eq 0 ]; then NET_UPSTREAM="$NET_SELECTED"; fi
  fi
  if [ "$NET_RC" -ne 0 ] && net_direct_ip "$NET_HOST"; then
    real_ip="$NET_DOH_FIRST"
    net_resolve_arg "$NET_HOST" "$real_ip"
    net_curl_once "$mode" "${NET_DOPT[@]}" "$@" --resolve "$NET_RESOLVE_ARG"
    if [ "$NET_RC" -eq 0 ]; then NET_UPSTREAM="manual-doh → $real_ip"; fi
  fi
  if [ "$NET_RC" -eq 0 ]; then NET_DOH="$NET_UPSTREAM"; fi
  return "$NET_RC"
}

net_wget_once() {         # net_wget_once <body|headers> <wget 模式参数...>
  [ $# -ge 1 ] || return 2
  local mode="$1"; shift
  net_throttle
  local w=("${NET_WOPT[@]}" -O "$NET_OUT" "${NET_WGET_H[@]}") err
  if err=$(wget "$@" "${w[@]}" "$NET_URL" 2>&1); then NET_RC=0; else NET_RC=$?; fi
  if [ "$mode" = headers ]; then
    # -S 把响应头打印到 stderr；GNU wget 带两空格缩进，统一去掉便于调用方解析
    printf '%s\n' "$err" | grep -iE '^(  )?(HTTP/|Location:)' | sed 's/^[[:space:]]*//' > "$NET_OUT" 2>/dev/null
  fi
  NET_CODE=$(printf '%s\n' "$err" | grep -o 'HTTP/[0-9.]* [0-9]\{3\}' | tail -1 | awk '{print $2}') || :
  if [ -z "$NET_CODE" ]; then NET_CODE=0; fi
  # 法律页只取首跳：--max-redirect=0 下 3xx 会让 wget 非零退出，同样视为正常结果
  if [ "$mode" = headers ]; then
    case "$NET_CODE" in 3[0-9][0-9]) NET_RC=0 ;; esac
  fi
  if [ "$NET_RC" -eq 0 ]; then NET_DOH="$NET_UPSTREAM"; fi
  return 0
}

net_fetch_once() {        # net_fetch_once <body|headers>：单次目标请求，不含 hosts 恢复
  local mode="$1"
  NET_CODE=0
  if [ "$NET_CURL" -eq 1 ]; then
    if [ "$NET_DIRECT" -eq 1 ]; then net_curl_direct "$mode"; else net_curl_once "$mode" "${NET_DOPT[@]}"; fi
  elif [ "$mode" = headers ]; then
    net_wget_once headers "${NET_WL[@]}"
  else
    net_wget_once body "${NET_WV[@]}"
  fi
}
net_fetch_body()  { net_fetch_once body; }
net_fetch_legal() { net_fetch_once headers; }

net_fetch() {             # net_fetch <local|direct> <host> <url> <youtube|instagram|legal> <outfile>
  [ $# -ge 5 ] || return 2
  local mode="$1" eps=() real_ip
  NET_RC=0; NET_CODE=0; NET_DOH=""; NET_NOTE=""; NET_IPS=""
  NET_DIRECT=0; NET_UPSTREAM=""; NET_SELECTED=""; NET_RETRY=""; NET_DOH_FIRST=""
  NET_HOST="$2"; NET_URL="$3"; NET_KIND="$4"; NET_OUT="$5"
  : > "$NET_OUT" 2>/dev/null

  # 上次 hosts 恢复失败：备份仍在，阻止任何后续请求
  if [ "$NET_HOSTS_BLOCKED" -eq 1 ]; then
    NET_NOTE="hosts 恢复失败（备份保留于 ${NET_HOSTS_BAK}），已阻止后续请求"
    NET_RC=1
    return 1
  fi
  # busybox wget 缺 -S 或 --max-redirect 时，在任何 DoH/hosts 修改前跳过法律页首跳探测
  # （不能禁跳转就会跟随 302，无法读取 302 首跳响应头；GNU wget 两者都保证支持）
  if [ "$NET_KIND" = "legal" ] && [ "$NET_CURL" -eq 0 ] &&
     { [ "$NET_WGET_SUPPORT_S" -eq 0 ] || [ "$NET_WGET_SUPPORT_MAX_REDIRECT" -eq 0 ]; }; then
    NET_NOTE="busybox wget 不支持 -S 或 --max-redirect，无法禁跳转读取 302 首跳响应头；装 curl 或 GNU wget 可启用法律页探测"
    return 0
  fi

  if [ "$mode" = "direct" ]; then
    if [ -n "$PROXY" ]; then
      NET_NOTE="已指定代理，无法绕过代理自身解析，跳过直连通道"; return 0
    fi
    # wget 直连须临时改写 HOSTS_FILE；默认禁止该副作用，须显式 -H 才放行
    # 必须在任何 DoH 查询 / hosts 修改之前跳过
    if [ "$NET_CURL" -eq 0 ] && [ "${ALLOW_HOSTS_OVERRIDE:-0}" -ne 1 ]; then
      NET_NOTE="wget 直连需临时改写 ${HOSTS_FILE}；默认禁止，显式传 -H 可启用（curl 不受影响）"
      return 0
    fi
    # curl 原生 --doh-url 自行解析，JSON DoH 仅用于填充 NET_IPS 供 DNS 比对，允许失败
    if [ "$NET_CURL" -eq 0 ] && ! net_doh_answers "$NET_HOST"; then
      NET_NOTE="DoH 解析失败，无法直连"; return 0
    fi
    NET_DIRECT=1
  fi

  net_headers_for "$NET_KIND"
  net_do_params

  if [ "$NET_CURL" -eq 1 ]; then
    if [ "$NET_DIRECT" -eq 1 ]; then
      mapfile -t eps < <(net_doh_endpoints)
      NET_SELECTED="${eps[0]:-}"
      NET_RETRY="${eps[1]:-}"
      # curl --doh-url 自行解析；额外做一次非阻塞 JSON DoH 填充 NET_IPS 供 DNS 比对，允许失败
      net_doh_answers "$NET_HOST" || :
    fi
  else
    NET_WOPT=(-T "$TIMEOUT")
    if [ "$NET_WGET_BUSYBOX" -eq 0 ]; then
      NET_WOPT+=("-$IP_VER")
      NET_WV=(-S --no-verbose)
      NET_WL=(--no-verbose -S --max-redirect=0)
    else
      if [ -n "$PROXY" ]; then NET_WOPT+=(-Y on); fi
      NET_WV=(-q)
      if [ "$NET_WGET_SUPPORT_S" -eq 1 ] && [ "$NET_WGET_SUPPORT_MAX_REDIRECT" -eq 1 ]; then
        NET_WL=(-q -S --max-redirect=0)
      else
        NET_WL=()
      fi
    fi
    if [ "$NET_DIRECT" -eq 1 ]; then
      if ! net_direct_ip "$NET_HOST"; then
        NET_NOTE="DoH 未返回 IPv$IP_VER 地址，无法直连"; return 0
      fi
      real_ip="$NET_DOH_FIRST"
      if ! net_hosts_override_apply "$real_ip" "$NET_HOST"; then
        if [ "$NET_HOSTS_BLOCKED" -eq 1 ]; then
          NET_NOTE="hosts 写入与恢复均失败（备份保留于 ${NET_HOSTS_BAK}），已阻止后续请求"
          NET_RC=1
          return 1
        fi
        NET_NOTE="$HOSTS_FILE 不可写（需 root），wget 无法固定解析结果；装 curl 可启用直连通道"
        return 0
      fi
      NET_UPSTREAM="wget + $HOSTS_FILE 临时覆盖 → $real_ip"
    fi
  fi

  # 每次请求后立即恢复 hosts；恢复失败则保留备份并阻止继续
  if [ "$NET_KIND" = "legal" ]; then net_fetch_legal; else net_fetch_body; fi
  if ! net_hosts_override_restore; then
    NET_NOTE="hosts 恢复失败（备份保留于 ${NET_HOSTS_BAK}），已阻止后续请求"
    NET_RC=1
  fi
  return 0
}
# 站点探针共享逻辑：结果隔离、页面分类、DNS 判定、出口信息、结论聚合。
# 由根目录 build.sh 拼接在 probes 平台探针之前；不依赖其它探针模块。

SITE_NAME="${SITE_NAME:-}"
PROBE_NAMES=()          # 本次参与的请求名（按入口 reset_results 的顺序）
RESULT_ST=()            # 状态（OK / NOREGION / NOPREM / CN / FAILED / BLOCKED / RATELIMIT）
RESULT_LABEL=()         # 状态文案
RESULT_REGION=()        # 地区码
RESULT_CODE=()          # HTTP 状态码（十进制整数）
RESULT_LOCATION=()      # Location 响应头（法律页探针）
RESULT_NOTE=()          # 未执行原因
RESULT_RAN=()           # 是否实际执行（0/1）
RESULT_SIZE=()          # 响应体字节数
RESULT_MIN_SIZE=()      # 页面最小大小阈值
RESULT_DEFAULT_MIN_SIZE=()  # 原始阈值（离线载入短文件时临时放宽，每轮恢复）
RESULT_URL=()           # 请求 URL（展示用）
RESULT_FILE=()          # 本次请求输出文件（raw 留存用）
RESULT_DOH=()           # 本次请求所用 DoH / 直连解析来源（NET_DOH 快照）
RESULT_NET_IPS=()       # 本次请求 DoH 官方解析集（NET_IPS 快照）
# 统一调度元数据（runner 遍历 local/direct 及探针时只读这些数组）
RESULT_CHANNEL=()       # local | direct
RESULT_HOST=()          # 请求 host
RESULT_KIND=()          # youtube | instagram | legal → 网络层与 classify_<kind> 共用
RESULT_RAW_SUFFIX=()    # raw 文件名后缀
RESULT_OFFLINE=()       # 离线 -i 时是否从 IN_HTML 载入（0/1）
RESULT_OFFLINE_NOTE=()  # 离线 -i 时跳过本地附加探针的原因
declare -A RESULT_IDX=()   # 名称 → 下标（关联数组）

# 每轮重建所有结果数组；双栈切换时必须调用，避免名列表与下标累积
reset_probe_results() {
  PROBE_NAMES=()
  RESULT_ST=() RESULT_LABEL=() RESULT_REGION=() RESULT_CODE=() RESULT_LOCATION=()
  RESULT_NOTE=() RESULT_RAN=() RESULT_SIZE=() RESULT_MIN_SIZE=() RESULT_DEFAULT_MIN_SIZE=()
  RESULT_URL=() RESULT_FILE=() RESULT_DOH=() RESULT_NET_IPS=()
  RESULT_CHANNEL=() RESULT_HOST=() RESULT_KIND=()
  RESULT_RAW_SUFFIX=() RESULT_OFFLINE=() RESULT_OFFLINE_NOTE=()
  RESULT_IDX=()
}

# 初始化一个探针结果槽位
# probe_slot <name> <min_size> <url> <channel> <host> <kind> <raw_suffix> [offline_ok] [offline_note]
# kind 同时供网络层（net_fetch）与分类层（classify_<kind>）使用，避免两套名字漂移
probe_slot() {
  local name="${1:-}" min_size="${2:-0}" url="${3:-}" channel="${4:-local}" host="${5:-}"
  local kind="${6:-html}" raw_suffix="${7:-$name}" offline_ok="${8:-0}" offline_note="${9:-}"
  local n="${#PROBE_NAMES[@]}"
  [ -n "$name" ] || return 1
  RESULT_IDX["$name"]=$n
  PROBE_NAMES+=("$name")
  RESULT_ST+=("")
  RESULT_LABEL+=("")
  RESULT_REGION+=("")
  RESULT_CODE+=(0)
  RESULT_LOCATION+=("")
  RESULT_NOTE+=("")
  RESULT_RAN+=(0)
  RESULT_SIZE+=(0)
  RESULT_MIN_SIZE+=("$min_size")
  RESULT_DEFAULT_MIN_SIZE+=("$min_size")
  RESULT_URL+=("$url")
  RESULT_FILE+=("$LOCATE_TMP/${name}.out")
  RESULT_DOH+=("")
  RESULT_NET_IPS+=("")
  RESULT_CHANNEL+=("$channel")
  RESULT_HOST+=("$host")
  RESULT_KIND+=("$kind")
  RESULT_RAW_SUFFIX+=("$raw_suffix")
  RESULT_OFFLINE+=("$offline_ok")
  RESULT_OFFLINE_NOTE+=("$offline_note")
}

# 判定一次请求结果：每个请求只写自己的槽位，绝不覆盖其它探针的 rc/code/note
# probe_apply <name> <rc> <code> <file> <note> <kind>
probe_apply() {
  local name="${1:-}" rc="${2:-0}" code="${3:-0}" file="${4:-}" note="${5:-}" kind="${6:-html}"
  local n="" size=0 c rc_n
  [ -n "$name" ] || return 1
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 1
  c=$(json_code "$code")
  rc_n=$(json_code "$rc")
  if [ -n "$file" ] && [ -f "$file" ]; then
    size=$(wc -c < "$file" 2>/dev/null | tr -d ' ')
    size=${size:-0}
  fi
  RESULT_CODE[n]=$c
  RESULT_SIZE[n]=$size
  RESULT_FILE[n]="$file"
  RESULT_NOTE[n]="$note"

  if [ -n "$note" ]; then
    RESULT_ST[n]=""; RESULT_LABEL[n]=""; RESULT_REGION[n]=""; RESULT_RAN[n]=0
    return 0
  fi
  RESULT_RAN[n]=1

  if [ "$rc_n" -ne 0 ]; then
    RESULT_ST[n]="FAILED"; RESULT_LABEL[n]="连接失败"; RESULT_REGION[n]=""
    return 0
  fi
  # 短响应的 429 / 403 优先按 HTTP 状态分类，不受最小页面大小阈值影响
  case "$c" in
    429) RESULT_ST[n]="RATELIMIT"; RESULT_LABEL[n]="被限流 (429)"; RESULT_REGION[n]=""; return 0 ;;
    403) RESULT_ST[n]="BLOCKED";   RESULT_LABEL[n]="被拒绝 (403)"; RESULT_REGION[n]=""; return 0 ;;
    200|0) : ;;
    *) [ "$c" -ge 400 ] 2>/dev/null && {
         RESULT_ST[n]="BLOCKED"; RESULT_LABEL[n]="HTTP $c"; RESULT_REGION[n]=""; return 0
       } ;;
  esac
  if [ "$size" -lt "${RESULT_MIN_SIZE[n]:-0}" ]; then
    RESULT_ST[n]="FAILED"; RESULT_LABEL[n]="连接失败"; RESULT_REGION[n]=""
    return 0
  fi
  "classify_${kind}" "$name" "$file" "$c"
}

# ---------- 出口 trace（Cloudflare CDN，纯 IP 访问，不需要 DNS） ----------
read_egress_trace() {       # 读取 Cloudflare 出口 IP / 地区，写入 EGRESS_IP / EGRESS_LOC
  local fam="${1:-4}" url trace
  if [ "$fam" -eq 6 ]; then
    url="https://[2606:4700:4700::1111]/cdn-cgi/trace"
  else
    url="https://1.1.1.1/cdn-cgi/trace"
  fi
  trace=$(http_get "$url" 2>/dev/null)
  EGRESS_IP=$(printf '%s' "$trace" | sed -n 's/^ip=//p' | head -1)
  EGRESS_LOC=$(printf '%s' "$trace" | sed -n 's/^loc=//p' | head -1)
}

# ---------- DNS 判定（本地解析 vs 官方 DoH 解析集） ----------
# 原则：公网 IP 不同不能单独判定本地解析被改写（CDN 会按来源分配不同边缘 IP）。
#       只有私网/fake-ip、通配符应答，或“官方解析集不同 + 两路地区不同”才判 VIADNS，
#       也只有这时 dns_rewritten 才为真。
analyze_dns() {            # analyze_dns <host> <local_dns_ip> <doh_set> <a_region> <b_region> <detail_suffix>
  local host="${1:-}" local_ip="${2:-}" doh_set="${3:-}" a_region="${4:-}" b_region="${5:-}" suffix="${6:-}"
  local wild_ip fam="${IP_VER:-4}"
  DNS_VERDICT=""; DNS_DETAIL=""; DNS_REWRITTEN=0

  if [ -z "$local_ip" ]; then
    DNS_VERDICT="UNKNOWN"; DNS_DETAIL="DNS 解析失败"
  elif [ "$fam" -eq 6 ]; then
    if is_private_v6 "$local_ip"; then
      DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到内网 IPv6 $local_ip"
    else
      DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $local_ip"
    fi
  elif is_private_v4 "$local_ip"; then
    DNS_VERDICT="VIADNS"; DNS_DETAIL="解析到非公网 IP $local_ip（DNS 解锁 / fake-ip）"
  else
    DNS_VERDICT="NATIVE"; DNS_DETAIL="公网 IP $local_ip"
  fi

  # 通配符 DNS 探测：不存在的随机子域居然能解析 → DNS 在应答一切
  wild_ip=$(resolve_host "test$RANDOM$RANDOM.$host")
  if [ -n "$wild_ip" ]; then
    DNS_VERDICT="VIADNS"; DNS_DETAIL="$DNS_DETAIL；通配符 DNS 应答 $wild_ip"
  fi

  # 官方 DoH 解析集仅作参考：IP 不同可能是 CDN 分配差异，不能单独定性
  if [ -n "$local_ip" ] && [ -n "$doh_set" ]; then
    if ! printf '%s\n' "$doh_set" | grep -qxF "$local_ip"; then
      if [ "$DNS_VERDICT" = "NATIVE" ] && [ -n "$a_region" ] && [ -n "$b_region" ] \
         && [ "$a_region" != "$b_region" ]; then
        DNS_VERDICT="VIADNS"
        DNS_DETAIL="$DNS_DETAIL；本地解析 $local_ip 不在官方解析集内，且两路地区不同"
      elif [ "$DNS_VERDICT" = "NATIVE" ]; then
        DNS_DETAIL="$DNS_DETAIL；本地解析 $local_ip 与官方解析集不同（CDN 差异，不能单独判定改写）"
      elif [ -n "$suffix" ]; then
        DNS_DETAIL="$DNS_DETAIL；$suffix"
      fi
    fi
  fi

  # 仅公网 IP 不同不报改写；dns_rewritten 与 VIADNS 严格一致
  if [ "$DNS_VERDICT" = "VIADNS" ]; then DNS_REWRITTEN=1; else DNS_REWRITTEN=0; fi
}

# ---------- raw 留存 ----------
save_raw() {              # save_raw <name> <后缀>
  local name="${1:-}" suffix="${2:-}" n="" file="" dest
  [ "${RAW:-0}" -eq 1 ] || return 0
  [ -n "$name" ] || return 0
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 0
  file="${RESULT_FILE[n]:-}"
  [ -n "$file" ] && [ -f "$file" ] || return 0
  dest="./${LOCATE_RAW_BASE:-locate}.${suffix}${LOCATE_RAW_SUFFIX:-}.html"
  cp "$file" "$dest" 2>/dev/null && echo "HTML ($name): $dest" >&2
}

# ---------- 单次请求（请求隔离 + 限速 + raw） ----------
# run_request <name> <channel> <host> <url> <kind> <raw_suffix> [note]
run_request() {
  local name="${1:-}" channel="${2:-local}" host="${3:-}" url="${4:-}" kind="${5:-html}" raw_suffix="${6:-}"
  local note="${7-}" n="" out=""
  [ -n "$name" ] || return 1
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || return 1
  out="${RESULT_FILE[n]:-}"
  [ -n "$out" ] || return 1
  : > "$out" 2>/dev/null
  # 每次请求独立重置并保存网络层状态，绝不沿用上一次的 NET_DOH / NET_IPS
  NET_DOH=""; NET_IPS=""
  if [ -z "$note" ]; then
    net_fetch "$channel" "$host" "$url" "$kind" "$out"
    if [ -n "${NET_NOTE:-}" ]; then
      note="$NET_NOTE"
      NET_DOH=""; NET_IPS=""
    else
      probe_apply "$name" "${NET_RC:-0}" "${NET_CODE:-0}" "$out" "" "$kind"
    fi
  fi
  RESULT_DOH[n]="$NET_DOH"
  RESULT_NET_IPS[n]="$NET_IPS"
  NET_DOH=""; NET_IPS=""
  if [ -n "$note" ]; then
    RESULT_NOTE[n]="$note"
    RESULT_ST[n]=""; RESULT_LABEL[n]=""; RESULT_REGION[n]=""; RESULT_RAN[n]=0
  elif [ "$kind" != "legal" ]; then
    # -r 只为实际执行的 HTML 请求保存原始文件；legal 响应头与跳过项不产生 html
    save_raw "$name" "$raw_suffix"
  fi
}

# ---------- 离线 HTML 载入 ----------
load_offline_html() {     # load_offline_html <name> <raw_suffix> [kind]
  local name="${1:-}" raw_suffix="${2:-}" kind="${3:-html}" n="" f=""
  [ -n "$name" ] || exit 2
  n="${RESULT_IDX[$name]:-}"
  [ -n "$n" ] || exit 2
  f="${RESULT_FILE[n]:-}"
  [ -n "$f" ] || exit 2
  [ -r "$IN_HTML" ] || { echo "读不到文件: $IN_HTML" >&2; exit 2; }
  cp "$IN_HTML" "$f" 2>/dev/null || exit 2
  RESULT_MIN_SIZE[n]=0     # 离线模式不拒绝短文件
  RESULT_DOH[n]=""; RESULT_NET_IPS[n]=""
  probe_apply "$name" 0 200 "$f" "" "$kind"
  save_raw "$name" "$raw_suffix"
}

# ---------- 通道跳过原因（公式化，与探针种类无关） ----------
direct_skip_note() {
  if [ -n "${PROXY:-}" ]; then
    printf '%s' "已指定代理，无法绕过代理自身解析，跳过直连通道"
  elif [ "${MODE_DIRECT:-always}" = "never" ]; then
    printf '%s' "已用 -N 关闭直连通道"
  elif [ -n "${IN_HTML:-}" ] && [ "${EXPLICIT_A:-0}" -eq 0 ]; then
    printf '%s' "离线分析模式，跳过直连通道（加 -a 可强制）"
  fi
}

# ---------- 结论聚合（保守：无足够证据时不宣称改写） ----------
# 参数：本地主站地区、直连主站地区、法律页本地地区、法律页直连地区、出口地区
build_verdict() {
  local a_reg="${1:-}" b_reg="${2:-}" al_reg="${3:-}" bl_reg="${4:-}" e_loc="${5:-}"
  local direct_label="${SITE_LABEL:-YouTube}"
  local a_st="${A_ST:-}" b_st="${B_ST:-}" a_label="${A_LABEL:-}" b_label="${B_LABEL:-}"
  local dns_verdict="${DNS_VERDICT:-}"
  VERDICT=""
  if [ -n "$b_st" ]; then
    if [ "$b_st" = "FAILED" ]; then
      VERDICT="直连不通 —— 本机只能靠本地解析（DNS 解锁）访问 $direct_label"
    elif [ "$b_st" = "CN" ]; then
      VERDICT="直连被识别为中国大陆 —— 本地解析掩盖了真实归属"
    elif [ "${SITE_NAME:-}" = "meta" ]; then
      if [ -z "$b_reg" ] && [ -z "$a_reg" ] && [ -z "$bl_reg" ] && [ -z "$al_reg" ]; then
        VERDICT="两路都没拿到地区信号（通道 A ${a_st} / 通道 B ${b_st}）"
      elif [ -n "$bl_reg" ] && [ -n "$al_reg" ] && [ "$al_reg" != "$bl_reg" ]; then
        VERDICT="Meta 法律页显示本地出口 ${al_reg}、直连出口 ${bl_reg}；地区不同，但需结合 DNS 与 IG 信号确认是否为 DNS 改写"
      elif [ -n "$b_reg" ] && [ -n "$a_reg" ] && [ "$a_reg" != "$b_reg" ]; then
        VERDICT="Instagram 直连地区 ${b_reg}、本地地区 ${a_reg}；地区不同，需结合法律页与 DNS 信号确认归属"
      elif [ -n "$a_reg" ] && [ -n "$b_reg" ] && [ "$a_reg" = "$b_reg" ]; then
        if [ "$dns_verdict" = "VIADNS" ]; then
          VERDICT="本地解析已被改写（fake-ip / 通配符），但两路出口地区都是 ${b_reg}"
        else
          VERDICT="两路地区一致（${b_reg}）—— 本地解析未改写出口归属"
        fi
      elif [ -n "$bl_reg" ] && [ -n "$al_reg" ] && [ "$al_reg" = "$bl_reg" ]; then
        if [ "$dns_verdict" = "VIADNS" ]; then
          VERDICT="本地解析已被改写（fake-ip / 通配符），但法律页两路地区都是 ${bl_reg}"
        else
          VERDICT="法律页两路地区一致（${bl_reg}）—— 未发现本地解析改写出口归属"
        fi
      elif [ -n "$b_reg" ] || [ -n "$bl_reg" ]; then
        VERDICT="直连地区 ${b_reg:-${bl_reg}}；本地解析未给出可对照的 Instagram 地区"
      else
        VERDICT="直连无地区信号（通道 B ${b_st}）；本地 ${a_st}${a_reg:+ ${a_reg}}"
      fi
    else
      # YouTube
      if [ "$a_st" = "OK" ] && [ -n "$a_reg" ] && [ -n "$b_reg" ] && [ "$a_reg" != "$b_reg" ]; then
        VERDICT="本机真实地区 ${b_reg}；本地解析（DNS 解锁）把 YouTube 出口伪装成 ${a_reg}"
      elif [ -n "$a_reg" ] && [ "$a_reg" = "$b_reg" ]; then
        if [ "$dns_verdict" = "VIADNS" ]; then
          VERDICT="本地解析已被改写（fake-ip / 通配符），但两路出口地区都是 ${b_reg}"
        else
          VERDICT="两路地区一致（${b_reg}）—— 本地解析未改写出口归属"
        fi
      else
        VERDICT="直连 ${b_label}${b_reg:+ ${b_reg}}；本地 ${a_label}${a_reg:+ ${a_reg}}"
      fi
    fi
    if [ -n "$e_loc" ] && [ -n "$b_reg" ] && [ "$e_loc" != "$b_reg" ]; then
      if [ "${SITE_NAME:-}" = "meta" ]; then
        VERDICT="$VERDICT（注：Cloudflare 看到出口在 ${e_loc}）"
      else
        VERDICT="$VERDICT（注：Cloudflare 看到出口在 ${e_loc}，Google 判定为 ${b_reg}）"
      fi
    fi
  fi
}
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
# 公共 CLI 与 runner：解析参数、初始化网络层、按「协议族 → 通道 → probe」遍历，
# 每次请求独立保存 NET_DOH / NET_IPS 状态并独立解析判定。
# 由根目录 build.sh 拼接在平台探针之后、平台入口之前；本文件只定义函数，
# 真正的执行入口是平台入口末尾的 runner_main "$@"（此时 usage / 变量 / 探针均已就位）。

# ---------- 公共 CLI（原样保留 -46x:i:D:jaNrh，新增 -H） ----------
locate_parse_args() {
  # 变量初始化在解析之前完成，保证 set -u 下任何分支（尤其 -h / -j / -i）都不炸
  IP_VER="${IP_VER:-4}"
  IP_VER_SET="${IP_VER_SET:-0}"
  PROXY="${PROXY:-}"
  JSON="${JSON:-0}"
  RAW="${RAW:-0}"
  TIMEOUT="${TIMEOUT:-15}"
  IN_HTML="${IN_HTML:-}"
  MODE_DIRECT="${MODE_DIRECT:-always}"
  EXPLICIT_A="${EXPLICIT_A:-0}"
  DOH_URL="${DOH_URL:-}"
  ALLOW_HOSTS_OVERRIDE=0
  OPTIND=1
  while getopts ":46x:i:D:jaNrhH" opt; do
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
      H) ALLOW_HOSTS_OVERRIDE=1 ;;
      *) echo "未知参数，-h 查看用法" >&2; exit 2 ;;
    esac
  done
  locate_colors_init
}

# ---------- 展示：JSON 与中文界面均由各站点入口提供 ----------
display_text() {
  echo
  echo "${C_B}${LOCATE_TITLE:-}${C_N}  (IPv${IP_VER:-4})"
  display_lines
  echo
}

# ---------- 统一通道与探针调度（local/direct 共用一套遍历） ----------
# 各探针的 channel/host/url/kind/raw_suffix/离线行为由入口 reset_results 中的
# probe_slot 声明；runner 只按 PROBE_NAMES 顺序遍历，不再有两套手写调度。
run_channels() {
  local name n channel host url kind raw_suffix offline_ok offline_note the_note note_direct
  note_direct=$(direct_skip_note)
  for name in "${PROBE_NAMES[@]}"; do
    n="${RESULT_IDX[$name]}"
    channel="${RESULT_CHANNEL[n]:-local}"
    host="${RESULT_HOST[n]:-}"
    url="${RESULT_URL[n]:-}"
    kind="${RESULT_KIND[n]:-html}"
    raw_suffix="${RESULT_RAW_SUFFIX[n]:-$name}"
    offline_ok="${RESULT_OFFLINE[n]:-0}"
    offline_note="${RESULT_OFFLINE_NOTE[n]:-}"
    the_note=""
    if [ -n "$IN_HTML" ] && [ "$channel" = "local" ] && [ "$offline_ok" -eq 1 ]; then
      # -i 指定的文件始终作为主 local 探针；-a 只额外开启其余在线探针
      load_offline_html "$name" "$raw_suffix" "$kind"
      continue
    fi
    if [ -n "$IN_HTML" ] && [ "$EXPLICIT_A" -eq 0 ]; then
      if [ "$channel" = "direct" ]; then
        the_note="$note_direct"
      elif [ -n "$offline_note" ]; then
        the_note="$offline_note"
      else
        the_note="离线分析模式，跳过此项探测（加 -a 可强制）"
      fi
    elif [ "$channel" = "direct" ] && [ -n "$note_direct" ]; then
      the_note="$note_direct"
    fi
    if [ -n "$the_note" ]; then
      RESULT_NOTE[n]="$the_note"
      RESULT_ST[n]=""; RESULT_LABEL[n]=""; RESULT_REGION[n]=""; RESULT_RAN[n]=0
      RESULT_DOH[n]=""; RESULT_NET_IPS[n]=""
      continue
    fi
    run_request "$name" "$channel" "$host" "$url" "$kind" "$raw_suffix"
  done
}

# ---------- 单次协议族遍历 ----------
run_family() {            # run_family <4|6>
  local fam="${1:-4}" name n
  IP_VER="$fam"
  LOCATE_RAW_SUFFIX=""
  [ "$DUAL" -eq 1 ] && LOCATE_RAW_SUFFIX=".$([ "$fam" -eq 4 ] && echo v4 || echo v6)"

  # 双栈每轮彻底重建结果槽位与展示全局变量，杜绝跨协议族残留
  reset_probe_results
  reset_results
  for name in "${PROBE_NAMES[@]}"; do
    n="${RESULT_IDX[$name]}"
    : > "${RESULT_FILE[n]}" 2>/dev/null
    RESULT_MIN_SIZE[n]="${RESULT_DEFAULT_MIN_SIZE[n]:-0}"
  done
  A_ST=""; A_LABEL=""; A_REGION=""
  B_ST=""; B_LABEL=""; B_REGION=""; B_NOTE=""
  AL_ST=""; AL_LABEL=""; AL_REGION=""; AL_LOCATION=""; AL_NOTE=""
  BL_ST=""; BL_LABEL=""; BL_REGION=""; BL_LOCATION=""; BL_NOTE=""
  DOH_USED=""; EGRESS_IP=""; EGRESS_LOC=""; LOCAL_DNS_IP=""
  DNS_VERDICT=""; DNS_DETAIL=""; DNS_REWRITTEN=0; VERDICT=""

  run_channels
  finalize_results

  if [ "$JSON" -eq 1 ]; then
    emit_family_json
  else
    display_text
  fi
}

# ---------- 主入口 ----------
runner_main() {
  locate_parse_args "$@"
  # net_init 失败必须直接退出（不继续探测）
  net_init || exit $?

  # ---------- 公网协议族自动检测 ----------
  # 仅在未显式指定协议族/代理/离线分析时自动选择；-j、-N 仍照常自动选择
  AUTO_SELECT=1
  [ "$IP_VER_SET" -eq 1 ] && AUTO_SELECT=0
  [ -n "$PROXY" ] && AUTO_SELECT=0
  [ -n "$IN_HTML" ] && AUTO_SELECT=0

  DUAL=0
  if [ "$AUTO_SELECT" -eq 1 ]; then
    # 调试/测试用：LOCATE_FAMILY_OVERRIDE 非空时直接替换检测结果（"4" / "6" / "4 6"）
    FAMILIES="${LOCATE_FAMILY_OVERRIDE:-}"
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

  if [ "$DUAL" -eq 1 ]; then
    if [ "$JSON" -eq 1 ]; then
      local j4="$LOCATE_TMP/family.4.json" j6="$LOCATE_TMP/family.6.json"
      run_family 4 > "$j4"
      run_family 6 > "$j6"
      printf '{\n  "ipv4": %s,\n  "ipv6": %s\n}\n' "$(cat "$j4")" "$(cat "$j6")"
    else
      run_family 4
      run_family 6
    fi
  else
    run_family "$IP_VER"
  fi
}
# Meta 地区定位入口：Instagram SSR + Meta 法律页地理重定向，双通道对照。
# 由根目录 bash build.sh 按固定顺序拼接生成 scripts/meta-locate.sh。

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
ALLOW_HOSTS_OVERRIDE=0

LOCATE_SITE="meta"
SITE_NAME="meta"
LOCATE_TITLE="Meta 地区定位"
LOCATE_RAW_BASE="meta-instagram"
SITE_LABEL="Instagram"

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
      wget 模式下通道 B 默认跳过（避免临时改写 HOSTS_FILE）；仅显式 -H 才允许临时覆盖
      HOSTS_FILE（默认 /etc/hosts，需可写/root）并立即恢复，且会先经 DoH 解析。
      curl 模式用 --doh-url / --resolve，不改 hosts，-H 对其无影响；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。

用法：
  ./meta-locate.sh               # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
                                 #   只有一种时只测那一种；都没有时回退 IPv4
  ./meta-locate.sh -N            # 只测通道 A
  ./meta-locate.sh -D https://dns.google/resolve   # 指定 DoH
  ./meta-locate.sh -6            # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
  ./meta-locate.sh -H            # wget 模式显式允许临时改写并恢复 HOSTS_FILE 以启用通道 B
                                 #   （默认跳过通道 B；curl 模式不受影响）
  ./meta-locate.sh -x http://127.0.0.1:8080        # 走 HTTP 代理
  ./meta-locate.sh -j            # JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
  ./meta-locate.sh -r            # 保留 HTML 到 ./meta-instagram.{local,direct}.html
                                 #   v4/v6 都测时文件名加 .v4/.v6：./meta-instagram.local.v4.html
  ./meta-locate.sh -i page.html  # 离线分析已保存的 Instagram 首页；此时只分析该文件，
                                 #   不发起 Meta 法律页探测（加 -a 可强制两路在线探测）
=============================================================================
USAGE
}

# ---------- 平台配置：结果槽位 / 独立解析 / 展示 ----------
# 调度元数据（通道、host、url、kind、raw 后缀、离线跳过原因）交给 runner 统一遍历
# 顺序与原先请求顺序一致：ig_local → legal_local → ig_direct → legal_direct
reset_results() {
  probe_slot "ig_local"     "$IG_MIN_SIZE" "$IG_URL"        "local"  "$IG_HOST"        "instagram" "local"            1
  probe_slot "legal_local"  0             "$META_LEGAL_URL" "local"  "$META_LEGAL_HOST" "legal"     "local-meta-legal" 0 \
    "离线分析模式，跳过 Meta 法律页探测（加 -a 可强制）"
  probe_slot "ig_direct"    "$IG_MIN_SIZE" "$IG_URL"        "direct" "$IG_HOST"        "instagram" "direct"           0
  probe_slot "legal_direct" 0             "$META_LEGAL_URL" "direct" "$META_LEGAL_HOST" "legal"     "direct-meta-legal" 0
}

finalize_results() {
  local nl="${RESULT_IDX[ig_local]:-0}" nd="${RESULT_IDX[ig_direct]:-0}"
  local al="${RESULT_IDX[legal_local]:-0}" bl="${RESULT_IDX[legal_direct]:-0}"
  A_ST="${RESULT_ST[nl]:-}"; A_LABEL="${RESULT_LABEL[nl]:-}"; A_REGION="${RESULT_REGION[nl]:-}"
  B_ST="${RESULT_ST[nd]:-}"; B_LABEL="${RESULT_LABEL[nd]:-}"; B_REGION="${RESULT_REGION[nd]:-}"
  B_NOTE="${RESULT_NOTE[nd]:-}"
  AL_ST="${RESULT_ST[al]:-}"; AL_LABEL="${RESULT_LABEL[al]:-}"; AL_REGION="${RESULT_REGION[al]:-}"
  AL_LOCATION="${RESULT_LOCATION[al]:-}"; AL_NOTE="${RESULT_NOTE[al]:-}"
  BL_ST="${RESULT_ST[bl]:-}"; BL_LABEL="${RESULT_LABEL[bl]:-}"; BL_REGION="${RESULT_REGION[bl]:-}"
  BL_LOCATION="${RESULT_LOCATION[bl]:-}"; BL_NOTE="${RESULT_NOTE[bl]:-}"
  DOH_USED="${RESULT_DOH[nd]:-}"

  EGRESS_IP=""; EGRESS_LOC=""
  if [ -n "$B_ST" ] || [ -n "$BL_ST" ]; then
    read_egress_trace "${IP_VER:-4}"
  fi

  LOCAL_DNS_IP=$(resolve_host "$IG_HOST")
  analyze_dns "$IG_HOST" "$LOCAL_DNS_IP" "${RESULT_NET_IPS[nd]:-}" \
    "$A_REGION" "$B_REGION" "本地解析与官方解析集不同"

  build_verdict "$A_REGION" "$B_REGION" "$AL_REGION" "$BL_REGION" "$EGRESS_LOC"
}

emit_family_json() {
  local nl="${RESULT_IDX[ig_local]:-0}" nd="${RESULT_IDX[ig_direct]:-0}"
  local al="${RESULT_IDX[legal_local]:-0}" bl="${RESULT_IDX[legal_direct]:-0}"
  printf '{\n'
  printf '  "transport": "%s",\n' "$(json_escape "${TRANSPORT:-}")"
  printf '  "local": {\n'
  printf '    "url": "%s",\n' "$(json_escape "$IG_URL")"
  printf '    "status": "%s",\n' "$(json_escape "${RESULT_ST[nl]:-}")"
  printf '    "status_label": "%s",\n' "$(json_escape "${RESULT_LABEL[nl]:-}")"
  printf '    "region": "%s",\n' "$(json_escape "${RESULT_REGION[nl]:-}")"
  printf '    "resolved_ip": "%s",\n' "$(json_escape "${LOCAL_DNS_IP:-}")"
  printf '    "unlock_type": "%s",\n' "$(json_escape "${DNS_VERDICT:-}")"
  printf '    "dns_detail": "%s",\n' "$(json_escape "${DNS_DETAIL:-}")"
  printf '    "dns_rewritten": %s,\n' "$([ "${DNS_REWRITTEN:-0}" -eq 1 ] && echo true || echo false)"
  printf '    "http_code": %d\n' "$(json_code "${RESULT_CODE[nl]:-0}")"
  printf '  },\n'
  printf '  "local_meta_legal": {\n'
  printf '    "url": "%s",\n' "$(json_escape "$META_LEGAL_URL")"
  printf '    "ran": %s,\n' "$([ -z "${RESULT_NOTE[al]:-}" ] && echo true || echo false)"
  printf '    "status": "%s",\n' "$(json_escape "${RESULT_ST[al]:-}")"
  printf '    "status_label": "%s",\n' "$(json_escape "${RESULT_LABEL[al]:-}")"
  printf '    "region": "%s",\n' "$(json_escape "${RESULT_REGION[al]:-}")"
  printf '    "http_code": %d,\n' "$(json_code "${RESULT_CODE[al]:-0}")"
  printf '    "location": "%s",\n' "$(json_escape "${RESULT_LOCATION[al]:-}")"
  printf '    "note": "%s"\n' "$(json_escape "${RESULT_NOTE[al]:-}")"
  printf '  },\n'
  printf '  "direct": {\n'
  printf '    "ran": %s,\n' "$([ -n "${RESULT_ST[nd]:-}" ] && echo true || echo false)"
  printf '    "status": "%s",\n' "$(json_escape "${RESULT_ST[nd]:-}")"
  printf '    "status_label": "%s",\n' "$(json_escape "${RESULT_LABEL[nd]:-}")"
  printf '    "region": "%s",\n' "$(json_escape "${RESULT_REGION[nd]:-}")"
  printf '    "doh": "%s",\n' "$(json_escape "${DOH_USED:-}")"
  printf '    "egress_ip": "%s",\n' "$(json_escape "${EGRESS_IP:-}")"
  printf '    "egress_loc": "%s",\n' "$(json_escape "${EGRESS_LOC:-}")"
  printf '    "note": "%s"\n' "$(json_escape "${RESULT_NOTE[nd]:-}")"
  printf '  },\n'
  printf '  "direct_meta_legal": {\n'
  printf '    "url": "%s",\n' "$(json_escape "$META_LEGAL_URL")"
  printf '    "ran": %s,\n' "$([ -z "${RESULT_NOTE[bl]:-}" ] && echo true || echo false)"
  printf '    "status": "%s",\n' "$(json_escape "${RESULT_ST[bl]:-}")"
  printf '    "status_label": "%s",\n' "$(json_escape "${RESULT_LABEL[bl]:-}")"
  printf '    "region": "%s",\n' "$(json_escape "${RESULT_REGION[bl]:-}")"
  printf '    "http_code": %d,\n' "$(json_code "${RESULT_CODE[bl]:-0}")"
  printf '    "location": "%s",\n' "$(json_escape "${RESULT_LOCATION[bl]:-}")"
  printf '    "note": "%s"\n' "$(json_escape "${RESULT_NOTE[bl]:-}")"
  printf '  },\n'
  printf '  "ip_version": %d,\n' "${IP_VER:-4}"
  printf '  "proxy": "%s",\n' "$(json_escape "${PROXY:-}")"
  printf '  "verdict": "%s"\n' "$(json_escape "${VERDICT:-}")"
  printf '}\n'
}

display_lines() {
  local nl="${RESULT_IDX[ig_local]:-0}" nd="${RESULT_IDX[ig_direct]:-0}"
  local al="${RESULT_IDX[legal_local]:-0}" bl="${RESULT_IDX[legal_direct]:-0}"
  loc_line "Local DNS / IG" "${RESULT_REGION[nl]:-}" "${RESULT_ST[nl]:-}" "${RESULT_LABEL[nl]:-}" "" "$IG_URL"
  loc_line "Local DNS / Meta" "${RESULT_REGION[al]:-}" "${RESULT_ST[al]:-}" "${RESULT_LABEL[al]:-}" "${RESULT_NOTE[al]:-}" "$META_LEGAL_URL"
  loc_line "DoH / IG" "${RESULT_REGION[nd]:-}" "${RESULT_ST[nd]:-}" "${RESULT_LABEL[nd]:-}" "${RESULT_NOTE[nd]:-}" "$IG_URL"
  loc_line "DoH / Meta" "${RESULT_REGION[bl]:-}" "${RESULT_ST[bl]:-}" "${RESULT_LABEL[bl]:-}" "${RESULT_NOTE[bl]:-}" "$META_LEGAL_URL"
}

# 入口：所有变量与函数均已定义后才执行 CLI / 网络 / 探测
runner_main "$@"
