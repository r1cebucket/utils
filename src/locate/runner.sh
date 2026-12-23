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
