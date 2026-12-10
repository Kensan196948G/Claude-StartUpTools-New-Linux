#!/usr/bin/env bash
# ============================================================
# core-healthcheck.sh — ClaudeOS 中核サービスの死活を 1 コマンドで検査する
#
# 目的: 2026-11-28 19:40 の障害（nvm の node 実体が一時消失 → unit が 203/EXEC で
#       起動失敗 → systemd の起動上限で停止 → **11 日間 無警告**）を二度と見逃さない。
#       そのとき「本番コンソールが落ちていること」を検知する仕組みが無かった。
#
# 使い方:
#   core-healthcheck.sh [--json] [--no-state] [--timeout SEC] [--restart-if-down]
#
#     --json           最終行に 1 行 JSON を出す（人間向けログは stdout/stderr）
#     --no-state       状態ファイルを書かない（既定は $CLAUDEOS_HOME/health/core-healthcheck.json）
#     --timeout SEC    HTTP のタイムアウト秒（既定 5）
#     --restart-if-down 落ちている unit を systemctl --user restart する（**既定は無効**）
#     -h, --help       このヘルプ
#
# 検査項目（PASS / FAIL / WARN）:
#   1. unit 状態      ActiveState=active かつ SubState=running（FAIL）
#   2. unit 自動起動  UnitFileState=enabled（WARN。disabled は再起動後に戻らない）
#   3. HTTP health    各エンドポイントが 200 かつ本体が期待どおり（FAIL）
#   4. commit 一致    本番コンソールと本番 dashboard の commit が同一（WARN）
#   5. 昇格台帳       直近の昇格からの経過日数（情報。判定には使わない）
#
# exit: 0 すべて PASS（WARN は許容） / 1 FAIL あり / 2 引数エラー
#
# 設計上の注意:
#   - **読み取り専用が既定**。--restart-if-down を明示したときだけ restart する。
#   - unit 名・ポートは定数。引数で差し替えない（本番の宛先を誤らないため）。
#   - テスト用に systemctl / curl を CORE_HC_SYSTEMCTL / CORE_HC_CURL で差し替えられる。
#   - 秘密情報は扱わない（health の応答 JSON は ok/commit 程度しか見ない）。
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

SYSTEMCTL="${CORE_HC_SYSTEMCTL:-systemctl}"
CURL="${CORE_HC_CURL:-curl}"
HOST="127.0.0.1"
TIMEOUT=5
JSON=0
WRITE_STATE=1
RESTART_IF_DOWN=0

# unit|port|kind|label
CORE_UNITS=(
  "claudeos-web-startup.service|3740|console|本番コンソール"
  "claude-startuptools-dashboard.service|3737|dashboard|本番ダッシュボード"
  "claudeos-web-startup-stg.service|3742|console|Staging コンソール"
  "claude-startuptools-dashboard-stg.service|3743|dashboard|Staging ダッシュボード"
  "claude-startuptools-ttyd.service|3741|terminal|端末ゲートウェイ"
)

# 集計用（FAIL と WARN を別に持つ）
N_PASS=0
N_FAIL=0
N_WARN=0
RESULTS=()

_usage() {
  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

hc__require_value() {
  local opt="$1" value="${2:-}"
  if [[ -z "$value" ]]; then
    log_error "$opt には値が必要です"
    exit 2
  fi
}

# hc__record <status> <id> <detail> — 1 検査分を記録して表示する
hc__record() {
  local status="$1" id="$2" detail="$3"
  case "$status" in
    PASS) N_PASS=$((N_PASS + 1)) ;;
    WARN) N_WARN=$((N_WARN + 1)) ;;
    FAIL) N_FAIL=$((N_FAIL + 1)) ;;
    *) log_error "内部エラー: 不正な status=$status"; exit 1 ;;
  esac
  RESULTS+=("$status|$id|$detail")
  case "$status" in
    PASS) log_ok "$id — $detail" ;;
    WARN) log_warn "$id — $detail" ;;
    FAIL) log_error "$id — $detail" ;;
  esac
}

# hc__unit_field <unit> <property> — systemctl show の 1 フィールド
hc__unit_field() {
  local unit="$1" prop="$2"
  "$SYSTEMCTL" --user show "$unit" -p "$prop" --value 2>/dev/null | head -1
}

# hc__http_code <url>
hc__http_code() {
  local url="$1"
  "$CURL" -s -m "$TIMEOUT" -o /dev/null -w '%{http_code}' "$url" 2>/dev/null || printf '000'
}

# hc__health_body <url>
hc__health_body() {
  local url="$1"
  "$CURL" -s -m "$TIMEOUT" "$url" 2>/dev/null || true
}

# hc__expected_ok <kind> <body> — 応答本体が「健全」を意味するか
hc__expected_ok() {
  local kind="$1" body="$2"
  case "$kind" in
    console) [[ "$body" == *'"ok":true'* ]] ;;
    dashboard) [[ "$body" == *'"status":"ok"'* ]] ;;
    terminal) return 0 ;;
    *) return 1 ;;
  esac
}

# hc__json_escape <text> — JSON 文字列用（" と \ のみ）
hc__json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

hc__emit_json() {
  local ok=false first=1 r status id detail
  [[ "$N_FAIL" -eq 0 ]] && ok=true
  printf '{"ok":%s,"checks":%d,"passed":%d,"failed":%d,"warnings":%d,"results":[' \
    "$ok" "$((N_PASS + N_WARN + N_FAIL))" "$N_PASS" "$N_FAIL" "$N_WARN"
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r status id detail <<<"$r"
    [[ "$first" -eq 0 ]] && printf ','
    first=0
    printf '{"id":"%s","status":"%s","detail":"%s"}' \
      "$(hc__json_escape "$id")" "$status" "$(hc__json_escape "$detail")"
  done
  printf ']}\n'
}

# hc__write_state — 直近の判定を残す（監視の観測点を増やす）
hc__write_state() {
  local home dir file tmp
  home="${CLAUDEOS_HOME:-$HOME/.claudeos}"
  dir="$home/health"
  file="$dir/core-healthcheck.json"
  if ! mkdir -p "$dir" 2>/dev/null; then
    log_warn "状態ディレクトリを作れません: $dir"
    return 0
  fi
  tmp="$file.tmp.$$"
  if hc__emit_json >"$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null; then
    :
  else
    rm -f "$tmp" 2>/dev/null || true
    log_warn "状態ファイルを書けません: $file"
  fi
}

# ------------------------------------------------------------
# 引数
# ------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --json) JSON=1; shift ;;
    --no-state) WRITE_STATE=0; shift ;;
    --timeout) hc__require_value "--timeout" "${2:-}"; TIMEOUT="$2"; shift 2 ;;
    --restart-if-down) RESTART_IF_DOWN=1; shift ;;
    -h | --help) _usage; exit 0 ;;
    *)
      log_error "不明な引数: $1"
      _usage >&2
      exit 2
      ;;
  esac
done

if [[ ! "$TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
  log_error "--timeout は 1 以上の整数が必要です: $TIMEOUT"
  exit 2
fi

log_info "core-healthcheck: 5 unit / 5 エンドポイントを検査します（既定は読み取りのみ）"

# ------------------------------------------------------------
# 1) unit 状態 + 2) 自動起動 + 3) HTTP health
# ------------------------------------------------------------
CONSOLE_COMMIT=""
DASHBOARD_COMMIT=""

for entry in "${CORE_UNITS[@]}"; do
  IFS='|' read -r unit port kind label <<<"$entry"

  active="$(hc__unit_field "$unit" ActiveState)"
  sub="$(hc__unit_field "$unit" SubState)"
  enabled="$(hc__unit_field "$unit" UnitFileState)"

  if [[ "$active" == "active" && "$sub" == "running" ]]; then
    hc__record PASS "unit:$unit" "$label は active/running"
  elif [[ "$RESTART_IF_DOWN" -eq 1 ]]; then
    # 自動復旧を試みる。成功したら WARN（=落ちていた事実は残すが運行は成功）、
    # 失敗したら FAIL。FAIL のままにすると自己修復した回でも timer が failed になる。
    if "$SYSTEMCTL" --user restart "$unit" 2>/dev/null; then
      log_info "restart を実行しました: $unit"
      sleep 2
      if [[ "$(hc__unit_field "$unit" ActiveState)" == "active" ]]; then
        hc__record WARN "unit:$unit" \
          "$label が ${active:-unknown}/${sub:-unknown} だったため restart して復帰"
      else
        hc__record FAIL "unit:$unit" "$label を restart しても復帰しません"
      fi
    else
      hc__record FAIL "unit:$unit" "$label の restart に失敗（${active:-unknown}/${sub:-unknown}）"
    fi
  else
    hc__record FAIL "unit:$unit" "$label が ${active:-unknown}/${sub:-unknown}（落ちています）"
  fi

  if [[ "$enabled" == "enabled" ]]; then
    hc__record PASS "enabled:$unit" "$label は自動起動 enabled"
  else
    hc__record WARN "enabled:$unit" "$label が ${enabled:-unknown}（再起動後に戻りません）"
  fi

  # 3) interpreter の実在（2026-11-28 の 203/EXEC はこれで検知できる）
  exec_start="$(hc__unit_field "$unit" ExecStart)"
  interp="$(printf '%s' "$exec_start" | sed -n 's/.*path=\([^ ;]*\).*/\1/p')"
  if [[ -z "$interp" ]]; then
    hc__record WARN "execinterp:$unit" "$label の ExecStart から interpreter を読めません"
  elif [[ -x "$interp" ]]; then
    hc__record PASS "execinterp:$unit" "$label の interpreter が実在 ($interp)"
  else
    hc__record FAIL "execinterp:$unit" "$label の interpreter が無い/実行不可: $interp（203/EXEC の原因）"
  fi

  if [[ "$kind" == "terminal" ]]; then
    url="http://$HOST:$port/terminal/"
    code="$(hc__http_code "$url")"
    if [[ "$code" == "200" ]]; then
      hc__record PASS "http:$unit" "$url -> 200"
    else
      hc__record FAIL "http:$unit" "$url -> $code（200 期待）"
    fi
  else
    url="http://$HOST:$port/api/health"
    code="$(hc__http_code "$url")"
    body="$(hc__health_body "$url")"
    if [[ "$code" != "200" ]]; then
      hc__record FAIL "http:$unit" "$url -> $code（200 期待）"
    elif ! hc__expected_ok "$kind" "$body"; then
      hc__record FAIL "http:$unit" "$url -> 200 だが本体が不健全: $(printf '%s' "$body" | head -c 120)"
    else
      hc__record PASS "http:$unit" "$url -> 200 かつ健全"
      if [[ "$kind" == "console" ]]; then
        CONSOLE_COMMIT="$(printf '%s' "$body" | sed -n 's/.*"commit":"\([0-9a-f]\{7,40\}\)".*/\1/p')"
      elif [[ "$kind" == "dashboard" ]]; then
        DASHBOARD_COMMIT="$(printf '%s' "$body" | sed -n 's/.*"commit":"\([0-9a-f]\{7,40\}\)".*/\1/p')"
      fi
    fi
  fi
done

# ------------------------------------------------------------
# 4) commit 一致（本番同士の食い違いは取り違えの兆候）
# ------------------------------------------------------------
if [[ -n "$CONSOLE_COMMIT" && -n "$DASHBOARD_COMMIT" ]]; then
  if [[ "$CONSOLE_COMMIT" == "$DASHBOARD_COMMIT" ]]; then
    hc__record PASS "commit-consistency" "本番コンソールと dashboard の commit が一致 ($CONSOLE_COMMIT)"
  else
    hc__record WARN "commit-consistency" "commit が不一致 (console=$CONSOLE_COMMIT dashboard=$DASHBOARD_COMMIT)"
  fi
else
  hc__record WARN "commit-consistency" "commit を取得できません (console=${CONSOLE_COMMIT:-未取得} dashboard=${DASHBOARD_COMMIT:-未取得})"
fi

# ------------------------------------------------------------
# 5) 昇格台帳（情報のみ）
# ------------------------------------------------------------
LEDGER="${CLAUDEOS_HOME:-$HOME/.claudeos}/releases/promotions.jsonl"
if [[ -f "$LEDGER" ]]; then
  last_at="$(tail -1 "$LEDGER" 2>/dev/null | sed -n 's/.*"at":"\([^"]*\)".*/\1/p')"
  if [[ -n "$last_at" ]]; then
    hc__record PASS "ledger" "直近の昇格/切戻し: $last_at"
  else
    hc__record WARN "ledger" "最終行から日時を読めません: $LEDGER"
  fi
else
  hc__record WARN "ledger" "昇格台帳がありません: $LEDGER"
fi

# ------------------------------------------------------------
# 結果
# ------------------------------------------------------------
if [[ "$N_FAIL" -eq 0 ]]; then
  log_ok "結果: すべて健全（$N_PASS PASS / $N_WARN WARN / 0 FAIL）"
else
  log_error "結果: $N_FAIL FAIL（$N_PASS PASS / $N_WARN WARN）"
fi

if [[ "$WRITE_STATE" -eq 1 ]]; then
  hc__write_state
fi

[[ "$JSON" -eq 1 ]] && hc__emit_json

[[ "$N_FAIL" -eq 0 ]] && exit 0
exit 1
