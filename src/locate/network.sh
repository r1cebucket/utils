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
