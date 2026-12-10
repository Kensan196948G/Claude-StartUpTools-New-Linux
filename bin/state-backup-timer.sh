#!/usr/bin/env bash
# ============================================================
# state-backup-timer.sh — ClaudeOS の Git 管理外データの定期退避 (systemd --user timer)
#
#   目的: bin/state-backup.sh backup を日次で実行し、state.json / config/config.json /
#         promotions.jsonl の退避を「忘れない」仕組みにする。手順書に書くだけでは実行されない。
#
#   設計: docs/architecture/STAGING_PRODUCTION_RUNBOOK.md (§3-6)
#
# 使い方:
#   state-backup-timer.sh --register [--keep N] [--on-calendar "<expr>"] [--dry-run]
#   state-backup-timer.sh --unregister [--dry-run]
#   state-backup-timer.sh --status
#
#   生成する unit (systemd --user):
#     claudeos-state-backup.service  Type=oneshot / ExecStart=<repo>/bin/state-backup.sh backup --keep N --json
#     claudeos-state-backup.timer    OnCalendar=*-*-* 03:30:00 / Persistent=true
#
# 安全:
#   - 読み取り元は既存ファイルのみ。退避先は $CLAUDEOS_HOME/backups/state。
#   - 実行は systemd --user の範囲。sudo・システム unit・ネットワークを使わない。
#   - systemctl は CCSU_SYSTEMCTL_BIN、unit 出力先は CCSU_SYSTEMD_UNIT_DIR で差し替え可（bats 用）。
#   - Persistent=true なので、停止していた日の分は起動後に 1 回補完される。
#
# exit: 0 成功 / 1 実行エラー / 2 引数エラー
# ============================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

UNIT_SERVICE="claudeos-state-backup.service"
UNIT_TIMER="claudeos-state-backup.timer"
DEFAULT_ON_CALENDAR="*-*-* 03:30:00"
SYSTEMCTL="${CCSU_SYSTEMCTL_BIN:-systemctl}"

SBT_ACTION=""
SBT_DRY_RUN=0
SBT_KEEP=14
SBT_ON_CALENDAR="$DEFAULT_ON_CALENDAR"
SBT_MIRROR="${CCSU_BACKUP_MIRROR:-}"
SBT_OFFSITE="${CCSU_BACKUP_OFFSITE:-}"
UNIT_DIR=""

_usage() {
  cat <<'USAGE'
state-backup-timer.sh — ClaudeOS の Git 管理外データの定期退避 (systemd --user timer)

USAGE:
  bin/state-backup-timer.sh --register [--keep N] [--mirror DIR] [--on-calendar "<expr>"] [--dry-run]
  bin/state-backup-timer.sh --unregister [--dry-run]
  bin/state-backup-timer.sh --status

OPTIONS:
  --register         unit を生成し daemon-reload → enable --now <timer>
  --unregister       disable --now して unit を削除
  --status           list-timers / systemctl show の結果を表示
  --keep <N>         保持世代数 (既定 14。0 は削除しない)
  --mirror <DIR>     外部コピー先（**別デバイス**）。指定すると毎回複製し sha256 を照合する
  --offsite <REMOTE> オフサイト先（rclone の remote:path）。rclone check で照合する
  --on-calendar <e>  OnCalendar 式 (既定 *-*-* 03:30:00)。Persistent=true で補完実行
  --dry-run          書き込まずに unit 本文と計画を表示
  -h, --help         このヘルプ

生成する unit: claudeos-state-backup.service / claudeos-state-backup.timer
USAGE
}

sbt__require_value() {
  local opt="$1" value="${2:-}"
  if [[ -z "$value" ]]; then
    log_error "$opt には値が必要です"
    exit 2
  fi
}

# sbt__no_control_chars <name> <value> — unit への行注入 (改行/CR) を拒否
sbt__no_control_chars() {
  local name="$1" value="$2"
  case "$value" in
    *$'\n'* | *$'\r'*)
      log_error "$name に改行/復帰文字は使えません"
      exit 2
      ;;
  esac
}

# sbt__validate_on_calendar <expr>
sbt__validate_on_calendar() {
  local expr="$1"
  sbt__no_control_chars "--on-calendar" "$expr"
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
    log_error "--on-calendar の式が不正です: $expr"
    exit 2
  fi
}

# sbt__resolve_unit_dir
sbt__resolve_unit_dir() {
  if [[ -n "${CCSU_SYSTEMD_UNIT_DIR:-}" ]]; then
    UNIT_DIR="$CCSU_SYSTEMD_UNIT_DIR"
  elif [[ -n "${CCSU_SYSTEMD_UNIT_PATH:-}" ]]; then
    UNIT_DIR="$(dirname "$CCSU_SYSTEMD_UNIT_PATH")"
  else
    UNIT_DIR="$HOME/.config/systemd/user"
  fi
  sbt__no_control_chars "unit ディレクトリ" "$UNIT_DIR"
}

# sbt__service_body
sbt__service_body() {
  local bash_bin mirror_arg=""
  bash_bin="$(command -v bash || echo /usr/bin/bash)"
  [[ -n "$SBT_MIRROR" ]] && mirror_arg=" --mirror $SBT_MIRROR"
  [[ -n "$SBT_OFFSITE" ]] && mirror_arg="$mirror_arg --offsite $SBT_OFFSITE"
  cat <<EOF
[Unit]
Description=ClaudeOS state backup (git-ignored data, keep $SBT_KEEP)
Documentation=file:$CCSU_ROOT/docs/architecture/STAGING_PRODUCTION_RUNBOOK.md
After=network.target

[Service]
Type=oneshot
WorkingDirectory=$CCSU_ROOT
ExecStart=$bash_bin $CCSU_ROOT/bin/state-backup.sh backup --keep $SBT_KEEP --json$mirror_arg
NoNewPrivileges=yes
PrivateTmp=yes
TimeoutStartSec=300
EOF
}

# sbt__timer_body
sbt__timer_body() {
  cat <<EOF
[Unit]
Description=Daily ClaudeOS state backup

[Timer]
OnCalendar=$SBT_ON_CALENDAR
Persistent=true
Unit=$UNIT_SERVICE

[Install]
WantedBy=timers.target
EOF
}

# sbt__assert_target — ExecStart が state-backup.sh backup を呼ぶことの自己検査
sbt__assert_target() {
  local body="$1" exec_line
  exec_line="$(printf '%s\n' "$body" | grep -E '^ExecStart=' || true)"
  if [[ "$exec_line" != *"state-backup.sh backup"* ]]; then
    log_error "ExecStart が state-backup.sh backup を呼んでいません"
    exit 1
  fi
}

# sbt__write_unit <path> <body>
sbt__write_unit() {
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
      if [[ -n "$SBT_ACTION" && "$SBT_ACTION" != "$1" ]]; then
        log_error "アクションは 1 つだけ指定できます ($SBT_ACTION と $1)"
        exit 2
      fi
      SBT_ACTION="$1"
      shift
      ;;
    --keep)
      sbt__require_value "--keep" "${2:-}"
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        log_error "--keep は 0 以上の整数が必要です: $2"
        exit 2
      fi
      SBT_KEEP="$2"
      shift 2
      ;;
    --on-calendar)
      sbt__require_value "--on-calendar" "${2:-}"
      sbt__validate_on_calendar "$2"
      SBT_ON_CALENDAR="$2"
      shift 2
      ;;
    --mirror)
      sbt__require_value "--mirror" "${2:-}"
      sbt__no_control_chars "--mirror" "$2"
      SBT_MIRROR="$2"
      shift 2
      ;;
    --offsite)
      sbt__require_value "--offsite" "${2:-}"
      sbt__no_control_chars "--offsite" "$2"
      SBT_OFFSITE="$2"
      shift 2
      ;;
    --dry-run) SBT_DRY_RUN=1; shift ;;
    -h | --help) _usage; exit 0 ;;
    *)
      log_error "不明な引数: $1"
      _usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$SBT_ACTION" ]]; then
  log_error "アクション (--register / --unregister / --status) を指定してください"
  exit 2
fi

sbt__resolve_unit_dir
SERVICE_PATH="$UNIT_DIR/$UNIT_SERVICE"
TIMER_PATH="$UNIT_DIR/$UNIT_TIMER"

# ------------------------------------------------------------
# --status
# ------------------------------------------------------------
if [[ "$SBT_ACTION" == "--status" ]]; then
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
if [[ "$SBT_ACTION" == "--unregister" ]]; then
  if [[ "$SBT_DRY_RUN" -eq 1 ]]; then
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
SERVICE_BODY="$(sbt__service_body)"
TIMER_BODY="$(sbt__timer_body)"
sbt__assert_target "$SERVICE_BODY"

if [[ "$SBT_DRY_RUN" -eq 1 ]]; then
  log_info "dry-run: systemd への書き込みは行いません"
  printf '=== %s ===\n%s\n\n' "$SERVICE_PATH" "$SERVICE_BODY"
  printf '=== %s ===\n%s\n\n' "$TIMER_PATH" "$TIMER_BODY"
  printf '計画: %s --user daemon-reload && %s --user enable --now %s\n' \
    "$SYSTEMCTL" "$SYSTEMCTL" "$UNIT_TIMER"
  exit 0
fi

mkdir -p "$UNIT_DIR"
sbt__write_unit "$SERVICE_PATH" "$SERVICE_BODY"
sbt__write_unit "$TIMER_PATH" "$TIMER_BODY"

if ! "$SYSTEMCTL" --user daemon-reload; then
  log_error "daemon-reload に失敗しました"
  exit 1
fi
if ! "$SYSTEMCTL" --user enable --now "$UNIT_TIMER"; then
  log_error "enable --now $UNIT_TIMER に失敗しました"
  exit 1
fi

log_ok "登録しました: $UNIT_TIMER（OnCalendar=$SBT_ON_CALENDAR / keep=$SBT_KEEP）"
exit 0
