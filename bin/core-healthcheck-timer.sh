#!/usr/bin/env bash
# ============================================================
# core-healthcheck-timer.sh — ClaudeOS 中核サービスの定期死活監視 (systemd --user timer)
#
#   目的: bin/core-healthcheck.sh を定期実行し、unit の停止・health 異常を
#         **起動から数分以内に** journal へ記録する。2026-11-28 の障害は
#         「落ちたことを誰も見ていなかった」ことが本質で、監視の有無が再発防止の要。
#
#   設計: docs/architecture/STAGING_PRODUCTION_RUNBOOK.md (§3-4)
#
# 使い方:
#   core-healthcheck-timer.sh --register [--interval 5min] [--on-calendar "<expr>"] [--dry-run]
#   core-healthcheck-timer.sh --unregister [--dry-run]
#   core-healthcheck-timer.sh --status
#
#   生成する unit (systemd --user):
#     claudeos-core-healthcheck.service  Type=oneshot / ExecStart=<repo>/bin/core-healthcheck.sh --json
#     claudeos-core-healthcheck.timer    OnBootSec=2min / OnUnitActiveSec=<interval> (既定 5min)
#
# 安全:
#   - 既定は **読み取り専用**。healthcheck に --restart-if-down を渡さない
#     （自動再起動は人間が unit を編集して明示的に有効化する。既定で本番を触らない）。
#   - 実行は systemd --user の範囲。sudo・システム unit・ネットワーク公開は行わない。
#   - systemctl は CCSU_SYSTEMCTL_BIN、unit 出力先は CCSU_SYSTEMD_UNIT_DIR で差し替え可（bats 用）。
#   - unit 名は固定（--unit は用意しない）。
#
# exit: 0 成功 / 1 実行エラー / 2 引数エラー
# ============================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

UNIT_SERVICE="claudeos-core-healthcheck.service"
UNIT_TIMER="claudeos-core-healthcheck.timer"
DEFAULT_INTERVAL="5min"
SYSTEMCTL="${CCSU_SYSTEMCTL_BIN:-systemctl}"

CHT_ACTION=""
CHT_DRY_RUN=0
CHT_INTERVAL="$DEFAULT_INTERVAL"
CHT_ON_CALENDAR=""
CHT_ON_CALENDAR_SET=0
CHT_RESTART_IF_DOWN=0
UNIT_DIR=""

_usage() {
  cat <<'USAGE'
core-healthcheck-timer.sh — ClaudeOS 中核サービスの定期死活監視 (systemd --user timer)

USAGE:
  bin/core-healthcheck-timer.sh --register [--interval 5min] [--on-calendar "<expr>"]
                                          [--restart-if-down] [--dry-run]
  bin/core-healthcheck-timer.sh --unregister [--dry-run]
  bin/core-healthcheck-timer.sh --status

OPTIONS:
  --register         unit を生成し daemon-reload → enable --now <timer>
  --unregister       disable --now して unit を削除
  --status           list-timers / systemctl show の結果を表示
  --interval <d>     実行間隔 (5min / 10min / 15min / 30min / 1h。既定 5min)
  --on-calendar <e>  OnUnitActiveSec の代わりに OnCalendar 式で指定する
  --restart-if-down  落ちている unit を自動で再起動する（**既定は無効＝読み取り専用**）
  --dry-run          書き込まずに unit 本文と計画を表示
  -h, --help         このヘルプ

生成する unit: claudeos-core-healthcheck.service / claudeos-core-healthcheck.timer
監視対象と判定は bin/core-healthcheck.sh が持つ（既定は読み取り専用・自動再起動しない）。
USAGE
}

cht__require_value() {
  local opt="$1" value="${2:-}"
  if [[ -z "$value" ]]; then
    log_error "$opt には値が必要です"
    exit 2
  fi
}

# cht__no_control_chars <name> <value> — unit への行注入 (改行/CR) を拒否
cht__no_control_chars() {
  local name="$1" value="$2"
  case "$value" in
    *$'\n'*|*$'\r'*)
      log_error "$name に改行/復帰文字は使えません"
      exit 2
      ;;
  esac
}

# cht__validate_interval <value> — 5min/10min/15min/30min/1h のみ
cht__validate_interval() {
  local value="$1"
  case "$value" in
    5min | 10min | 15min | 30min | 1h) : ;;
    *)
      log_error "--interval は 5min / 10min / 15min / 30min / 1h のいずれかです: $value"
      exit 2
      ;;
  esac
}

# cht__validate_on_calendar <expr> — 明らかな誤りと行注入だけを弾く
cht__validate_on_calendar() {
  local expr="$1"
  cht__no_control_chars "--on-calendar" "$expr"
  if [[ -z "$expr" ]]; then
    log_error "--on-calendar には式が必要です"
    exit 2
  fi
  if [[ ! "$expr" =~ ^[A-Za-z0-9*:,.~/+_\ -]+$ ]]; then
    log_error "--on-calendar に使えない文字が含まれています: $expr"
    exit 2
  fi
  if [[ ! "$expr" =~ [0-9] ]] &&
    [[ ! "$expr" =~ ^(minutely|hourly|daily|weekly|monthly|quarterly|semi-annually|yearly|annually)$ ]]; then
    log_error "--on-calendar の式が不正です (時刻・日付・キーワードのいずれかが必要): $expr"
    exit 2
  fi
}

# cht__resolve_unit_dir
cht__resolve_unit_dir() {
  if [[ -n "${CCSU_SYSTEMD_UNIT_DIR:-}" ]]; then
    UNIT_DIR="$CCSU_SYSTEMD_UNIT_DIR"
  elif [[ -n "${CCSU_SYSTEMD_UNIT_PATH:-}" ]]; then
    UNIT_DIR="$(dirname "$CCSU_SYSTEMD_UNIT_PATH")"
  else
    UNIT_DIR="$HOME/.config/systemd/user"
  fi
  cht__no_control_chars "unit ディレクトリ" "$UNIT_DIR"
}

# cht__notice_body — 監視の限界を unit に残す（過信防止）
cht__notice_body() {
  if [[ "$CHT_RESTART_IF_DOWN" -eq 1 ]]; then
    cat <<'NOTE'
# 自動再起動が有効 (--restart-if-down)。落ちている unit はこの timer が起こす。
# 起動失敗が続く場合は unit 側の StartLimitIntervalSec/Burst で回数が抑止される。
NOTE
  else
    cat <<'NOTE'
# この unit は「落ちていること」を記録するだけで、自動では復旧しない。
# 自動再起動を有効にする場合は --restart-if-down を付けて再登録する。
NOTE
  fi
}

# cht__service_body — service unit の本文
cht__service_body() {
  local bash_bin restart_flag=""
  bash_bin="$(command -v bash || echo /usr/bin/bash)"
  [[ "$CHT_RESTART_IF_DOWN" -eq 1 ]] && restart_flag=" --restart-if-down"
  cat <<EOF
[Unit]
Description=ClaudeOS core services health check$( [[ "$CHT_RESTART_IF_DOWN" -eq 1 ]] && printf ' (with auto-restart)' || printf ' (read-only, no auto-restart)' )
Documentation=file:$CCSU_ROOT/docs/architecture/STAGING_PRODUCTION_RUNBOOK.md
After=network.target

[Service]
Type=oneshot
WorkingDirectory=$CCSU_ROOT
ExecStart=$bash_bin $CCSU_ROOT/bin/core-healthcheck.sh --json$restart_flag
NoNewPrivileges=yes
PrivateTmp=yes
TimeoutStartSec=60
EOF
  cht__notice_body
}

# cht__timer_body — timer unit の本文
cht__timer_body() {
  cat <<EOF
[Unit]
Description=ClaudeOS core services health check (every ${CHT_INTERVAL})

[Timer]
OnBootSec=2min
EOF
  if [[ "$CHT_ON_CALENDAR_SET" -eq 1 ]]; then
    printf 'OnCalendar=%s\n' "$CHT_ON_CALENDAR"
  else
    printf 'OnUnitActiveSec=%s\n' "$CHT_INTERVAL"
  fi
  cat <<EOF
Persistent=false
Unit=$UNIT_SERVICE

[Install]
WantedBy=timers.target
EOF
}

# cht__assert_restart_flag — ExecStart の --restart-if-down が指定と一致することを自己検査
#   既定（フラグ無し）で自動再起動が混ざるのを防ぐ。指定時は必ず入っていることも確認する。
cht__assert_restart_flag() {
  local body="$1" exec_line
  exec_line="$(printf '%s\n' "$body" | grep -E '^ExecStart=' || true)"
  if [[ "$CHT_RESTART_IF_DOWN" -eq 1 ]]; then
    if [[ "$exec_line" != *"--restart-if-down"* ]]; then
      log_error "--restart-if-down を指定したのに ExecStart に入っていません"
      exit 1
    fi
  else
    if [[ "$exec_line" == *"--restart-if-down"* ]]; then
      log_error "ExecStart に --restart-if-down が入っています（既定は読み取り専用）"
      exit 1
    fi
  fi
}

# cht__write_unit <path> <body> — 同一ディレクトリ内で作って rename
cht__write_unit() {
  local path="$1" body="$2" tmp
  tmp="$path.tmp.$$"
  printf '%s\n' "$body" >"$tmp"
  mv -f "$tmp" "$path"
}

# ------------------------------------------------------------
# 引数
# ------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --register | --unregister | --status)
      if [[ -n "$CHT_ACTION" && "$CHT_ACTION" != "$1" ]]; then
        log_error "アクションは 1 つだけ指定できます ($CHT_ACTION と $1)"
        exit 2
      fi
      CHT_ACTION="$1"
      shift
      ;;
    --interval)
      cht__require_value "--interval" "${2:-}"
      cht__validate_interval "$2"
      CHT_INTERVAL="$2"
      shift 2
      ;;
    --on-calendar)
      cht__require_value "--on-calendar" "${2:-}"
      cht__validate_on_calendar "$2"
      CHT_ON_CALENDAR="$2"
      CHT_ON_CALENDAR_SET=1
      shift 2
      ;;
    --restart-if-down) CHT_RESTART_IF_DOWN=1; shift ;;
    --dry-run) CHT_DRY_RUN=1; shift ;;
    -h | --help) _usage; exit 0 ;;
    *)
      log_error "不明な引数: $1"
      _usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$CHT_ACTION" ]]; then
  log_error "アクション (--register / --unregister / --status) を指定してください"
  exit 2
fi

if [[ "$CHT_ON_CALENDAR_SET" -eq 1 && "$CHT_INTERVAL" != "$DEFAULT_INTERVAL" ]]; then
  log_error "--interval と --on-calendar は同時に指定できません（周期が曖昧になります）"
  exit 2
fi

cht__resolve_unit_dir
SERVICE_PATH="$UNIT_DIR/$UNIT_SERVICE"
TIMER_PATH="$UNIT_DIR/$UNIT_TIMER"

# ------------------------------------------------------------
# --status
# ------------------------------------------------------------
if [[ "$CHT_ACTION" == "--status" ]]; then
  log_info "timer: $UNIT_TIMER"
  "$SYSTEMCTL" --user list-timers "$UNIT_TIMER" --no-pager 2>/dev/null || true
  echo
  "$SYSTEMCTL" --user show "$UNIT_TIMER" -p LoadState,ActiveState,UnitFileState,NextElapseUSecRealtime 2>/dev/null || true
  echo
  "$SYSTEMCTL" --user show "$UNIT_SERVICE" -p LoadState,ActiveState,Result 2>/dev/null || true
  exit 0
fi

# ------------------------------------------------------------
# --unregister
# ------------------------------------------------------------
if [[ "$CHT_ACTION" == "--unregister" ]]; then
  if [[ "$CHT_DRY_RUN" -eq 1 ]]; then
    log_info "dry-run: 実行しません"
    printf 'systemctl --user disable --now %s\n' "$UNIT_TIMER"
    printf 'rm -f %s %s\n' "$SERVICE_PATH" "$TIMER_PATH"
    exit 0
  fi
  "$SYSTEMCTL" --user disable --now "$UNIT_TIMER" 2>/dev/null || true
  rm -f "$SERVICE_PATH" "$TIMER_PATH"
  "$SYSTEMCTL" --user daemon-reload 2>/dev/null || true
  log_ok "解除しました: $UNIT_TIMER"
  exit 0
fi

# ------------------------------------------------------------
# --register
# ------------------------------------------------------------
SERVICE_BODY="$(cht__service_body)"
TIMER_BODY="$(cht__timer_body)"
cht__assert_restart_flag "$SERVICE_BODY"

if [[ "$CHT_DRY_RUN" -eq 1 ]]; then
  log_info "dry-run: systemd への書き込みは行いません"
  printf '=== %s ===\n%s\n\n' "$SERVICE_PATH" "$SERVICE_BODY"
  printf '=== %s ===\n%s\n\n' "$TIMER_PATH" "$TIMER_BODY"
  printf '計画: %s --user daemon-reload && %s --user enable --now %s\n' \
    "$SYSTEMCTL" "$SYSTEMCTL" "$UNIT_TIMER"
  exit 0
fi

mkdir -p "$UNIT_DIR"
cht__write_unit "$SERVICE_PATH" "$SERVICE_BODY"
cht__write_unit "$TIMER_PATH" "$TIMER_BODY"

if ! "$SYSTEMCTL" --user daemon-reload; then
  log_error "daemon-reload に失敗しました"
  exit 1
fi
if ! "$SYSTEMCTL" --user enable --now "$UNIT_TIMER"; then
  log_error "enable --now $UNIT_TIMER に失敗しました"
  exit 1
fi

if [[ "$CHT_RESTART_IF_DOWN" -eq 1 ]]; then
  log_ok "登録しました: $UNIT_TIMER（OnUnitActiveSec=$CHT_INTERVAL / 自動再起動あり）"
else
  log_ok "登録しました: $UNIT_TIMER（OnUnitActiveSec=$CHT_INTERVAL / 読み取り専用）"
fi
exit 0
