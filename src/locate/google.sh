# YouTube 地区定位入口：本地 DNS 通道 + 直连通道 双路对照。
# 由根目录 bash build.sh 按固定顺序拼接生成 scripts/google-locate.sh。

set -uo pipefail

IP_VER=4
IP_VER_SET=0
PROXY=""
JSON=0
RAW=0
TIMEOUT=15
IN_HTML=""
MODE_DIRECT="always"
EXPLICIT_A=0
ALLOW_HOSTS_OVERRIDE=0

LOCATE_SITE="google"
SITE_NAME="youtube"
LOCATE_TITLE="Google 地区定位"
LOCATE_RAW_BASE="yt-premium"
SITE_LABEL="YouTube"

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
      wget 模式下通道 B 默认跳过（避免临时改写 HOSTS_FILE）；仅显式 -H 才允许临时覆盖
      HOSTS_FILE（默认 /etc/hosts，需可写/root）并立即恢复，且会先经 DoH 解析。
      curl 模式用 --doh-url / --resolve，不改 hosts，-H 对其无影响；-6 模式 DoH 直连 Cloudflare/Google 的 v6 端点。

用法：
  ./google-locate.sh             # 自动检测本机公网 v4/v6：两者都有时先后各测一遍；
                                 #   只有一种时只测那一种；都没有时回退 IPv4
  ./google-locate.sh -N          # 只测通道 A（省一次请求）
  ./google-locate.sh -D https://dns.google/resolve    # 指定 DoH 服务器
  ./google-locate.sh -6          # IPv6 双通道（通道 B 走 v6 DoH 端点，末位 v4 端点兜底 NAT64）
  ./google-locate.sh -H          # wget 模式显式允许临时改写并恢复 HOSTS_FILE 以启用通道 B
                                 #   （默认跳过通道 B；curl 模式不受影响）
  ./google-locate.sh -x http://127.0.0.1:8080         # 走 HTTP 代理（不做通道 B）
  ./google-locate.sh -j          # 输出 JSON（v4/v6 都测时为 {"ipv4":{...},"ipv6":{...}}）
  ./google-locate.sh -r          # 保留原始 HTML 到 ./yt-premium.{local,direct}.html
                                 #   v4/v6 都测时文件名加 .v4/.v6：./yt-premium.local.v4.html
  ./google-locate.sh -i page.html  # 离线分析已保存的 HTML（加 -a 才跑通道 B）
=============================================================================
USAGE
}

# ---------- 平台配置：结果槽位 / 独立解析 / 展示 ----------
# 调度元数据（通道、host、url、kind、raw 后缀、离线入口）交给 runner 统一遍历
reset_results() {
  probe_slot "yt_local"  "$YT_MIN_SIZE" "$YT_URL" "local"  "$YT_HOST" "youtube" "local"  1
  probe_slot "yt_direct" "$YT_MIN_SIZE" "$YT_URL" "direct" "$YT_HOST" "youtube" "direct" 0
}

finalize_results() {
  local nl="${RESULT_IDX[yt_local]:-0}" nd="${RESULT_IDX[yt_direct]:-0}"
  A_ST="${RESULT_ST[nl]:-}"; A_LABEL="${RESULT_LABEL[nl]:-}"; A_REGION="${RESULT_REGION[nl]:-}"
  B_ST="${RESULT_ST[nd]:-}"; B_LABEL="${RESULT_LABEL[nd]:-}"; B_REGION="${RESULT_REGION[nd]:-}"
  B_NOTE="${RESULT_NOTE[nd]:-}"
  DOH_USED="${RESULT_DOH[nd]:-}"

  EGRESS_IP=""; EGRESS_LOC=""
  if [ -n "$B_ST" ]; then
    read_egress_trace "${IP_VER:-4}"
  fi

  LOCAL_DNS_IP=$(resolve_host "$YT_HOST")
  analyze_dns "$YT_HOST" "$LOCAL_DNS_IP" "${RESULT_NET_IPS[nd]:-}" \
    "$A_REGION" "$B_REGION" "本地解析与官方解析集不同"

  build_verdict "$A_REGION" "$B_REGION" "" "" "$EGRESS_LOC"
}

emit_family_json() {
  local nl="${RESULT_IDX[yt_local]:-0}" nd="${RESULT_IDX[yt_direct]:-0}"
  printf '{\n'
  printf '  "transport": "%s",\n' "$(json_escape "${TRANSPORT:-}")"
  printf '  "local": {\n'
  printf '    "status": "%s",\n' "$(json_escape "${RESULT_ST[nl]:-}")"
  printf '    "status_label": "%s",\n' "$(json_escape "${RESULT_LABEL[nl]:-}")"
  printf '    "region": "%s",\n' "$(json_escape "${RESULT_REGION[nl]:-}")"
  printf '    "resolved_ip": "%s",\n' "$(json_escape "${LOCAL_DNS_IP:-}")"
  printf '    "unlock_type": "%s",\n' "$(json_escape "${DNS_VERDICT:-}")"
  printf '    "dns_detail": "%s",\n' "$(json_escape "${DNS_DETAIL:-}")"
  printf '    "dns_rewritten": %s,\n' "$([ "${DNS_REWRITTEN:-0}" -eq 1 ] && echo true || echo false)"
  printf '    "http_code": %d,\n' "$(json_code "${RESULT_CODE[nl]:-0}")"
  printf '    "html_size": %d\n' "$(json_code "${RESULT_SIZE[nl]:-0}")"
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
  printf '  "ip_version": %d,\n' "${IP_VER:-4}"
  printf '  "proxy": "%s",\n' "$(json_escape "${PROXY:-}")"
  printf '  "verdict": "%s"\n' "$(json_escape "${VERDICT:-}")"
  printf '}\n'
}

display_lines() {
  local nl="${RESULT_IDX[yt_local]:-0}" nd="${RESULT_IDX[yt_direct]:-0}"
  loc_line "Local DNS" "${RESULT_REGION[nl]:-}" "${RESULT_ST[nl]:-}" "${RESULT_LABEL[nl]:-}" "" "-"
  loc_line "DoH" "${RESULT_REGION[nd]:-}" "${RESULT_ST[nd]:-}" "${RESULT_LABEL[nd]:-}" "${RESULT_NOTE[nd]:-}" "-"
}

# 入口：所有变量与函数均已定义后才执行 CLI / 网络 / 探测
runner_main "$@"
