#!/usr/bin/env bats
# ============================================================
# core-healthcheck-timer.bats — bin/core-healthcheck-timer.sh のテスト
#
# 検証観点:
#   - --dry-run は unit 本文を表示するだけで、ファイルも systemctl 呼び出しも作らない
#   - --register が service/timer を生成し、daemon-reload → enable --now <timer> を呼ぶ
#   - ExecStart に --restart-if-down が入らない（既定は読み取り専用）
#   - --interval の妥当性、--interval と --on-calendar の排他、行注入の拒否
#   - --unregister が disable --now して unit を消す
#   - --status が list-timers / show を呼ぶ
#   - アクション未指定・不明引数は exit 2
#
# 隔離: systemctl は PATH スタブ、unit 出力先は $TEST_TEMP。
#       実 systemd・実 ~/.config/systemd/user には触れない。
# ============================================================

load '../helpers/common-setup'

setup() {
  _bats_common_setup
  CALLS="$TEST_TEMP/systemctl.calls"
  : >"$CALLS"
  make_stub_bin systemctl "printf 'systemctl %s\n' \"\$*\" >>'$CALLS'"
  export CCSU_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
  export CCSU_SYSTEMD_UNIT_DIR="$TEST_TEMP/units"
  SCRIPT="$REPO_ROOT/bin/core-healthcheck-timer.sh"
  SVC="$CCSU_SYSTEMD_UNIT_DIR/claudeos-core-healthcheck.service"
  TMR="$CCSU_SYSTEMD_UNIT_DIR/claudeos-core-healthcheck.timer"
}

teardown() { _bats_common_teardown; }

@test "アクション未指定は exit 2" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"アクション"* ]]
}

@test "不明な引数は exit 2" {
  run bash "$SCRIPT" --register --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"不明な引数"* ]]
}

@test "dry-run: unit 本文を表示し、ファイルも systemctl 呼び出しも作らない" {
  run bash "$SCRIPT" --register --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry-run"* ]]
  [[ "$output" == *"OnUnitActiveSec=5min"* ]]
  [[ "$output" == *"core-healthcheck.sh --json"* ]]
  [ ! -e "$CCSU_SYSTEMD_UNIT_DIR" ]
  [ ! -s "$CALLS" ]
}

@test "dry-run: --on-calendar を指定すると OnCalendar を書き OnUnitActiveSec を書かない" {
  run bash "$SCRIPT" --register --dry-run --on-calendar '*-*-* 06:15:00'
  [ "$status" -eq 0 ]
  [[ "$output" == *"OnCalendar=*-*-* 06:15:00"* ]]
  [[ "$output" != *"OnUnitActiveSec="* ]]
}

@test "--register: service/timer を生成し daemon-reload → enable --now timer を呼ぶ" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  [ -f "$SVC" ]
  [ -f "$TMR" ]
  grep -q -- "daemon-reload" "$CALLS"
  grep -q -- "enable --now claudeos-core-healthcheck.timer" "$CALLS"
}

@test "ExecStart に --restart-if-down を入れない（既定は読み取り専用）" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  ! grep -E '^ExecStart=' "$SVC" | grep -q -- "--restart-if-down"
  grep -qE '^ExecStart=.*core-healthcheck\.sh --json' "$SVC"
}

@test "timer は OnBootSec=2min を持ち Persistent=false" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  grep -q '^OnBootSec=2min' "$TMR"
  grep -q '^Persistent=false' "$TMR"
  grep -q '^Unit=claudeos-core-healthcheck.service' "$TMR"
}

@test "--interval 7min は exit 2" {
  run bash "$SCRIPT" --register --interval 7min
  [ "$status" -eq 2 ]
  [[ "$output" == *"--interval"* ]]
}

@test "--interval と --on-calendar の同時指定は exit 2" {
  run bash "$SCRIPT" --register --interval 10min --on-calendar '*-*-* 06:15:00'
  [ "$status" -eq 2 ]
  [[ "$output" == *"同時に指定できません"* ]]
}

@test "--on-calendar に改行を入れると exit 2" {
  run bash "$SCRIPT" --register --on-calendar $'*-*-* 06:15:00\nExecStart=/bin/evil'
  [ "$status" -eq 2 ]
  [[ "$output" == *"改行"* ]]
}

@test "--unregister: disable --now して unit を削除する" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  run bash "$SCRIPT" --unregister
  [ "$status" -eq 0 ]
  grep -q -- "disable --now claudeos-core-healthcheck.timer" "$CALLS"
  [ ! -e "$SVC" ]
  [ ! -e "$TMR" ]
}

@test "--status は list-timers / show を呼ぶ" {
  run bash "$SCRIPT" --status
  [ "$status" -eq 0 ]
  grep -q -- "list-timers claudeos-core-healthcheck.timer" "$CALLS"
}

@test "systemctl 失敗時は exit 1" {
  make_stub_bin systemctl "exit 1"
  run bash "$SCRIPT" --register
  [ "$status" -eq 1 ]
  [[ "$output" == *"失敗"* ]]
}

@test "--restart-if-down を付けると ExecStart に反映される（自動復旧）" {
  run bash "$SCRIPT" --register --restart-if-down
  [ "$status" -eq 0 ]
  grep -E '^ExecStart=' "$SVC" | grep -q -- "--restart-if-down"
  grep -q 'with auto-restart' "$SVC"
}

@test "既定（--restart-if-down なし）では自動復旧しない" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  ! grep -E '^ExecStart=' "$SVC" | grep -q -- "--restart-if-down"
  grep -q 'no auto-restart' "$SVC"
}

