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
