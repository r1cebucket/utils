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
