#!/usr/bin/env bats
# ============================================================
# state-backup-timer.bats — bin/state-backup-timer.sh のテスト
#
# 検証観点:
#   - --dry-run は unit 本文を表示するだけで、ファイルも systemctl 呼び出しも作らない
#   - --register が service/timer を生成し daemon-reload → enable --now <timer> を呼ぶ
#   - ExecStart が state-backup.sh backup を呼ぶ（自己検査）
#   - OnCalendar 既定 / Persistent=true / --keep の反映と検証
#   - --unregister が disable --now して unit を消す
#   - --status が list-timers / show を呼ぶ
#   - アクション未指定・不明引数・行注入は exit 2 / systemctl 失敗は exit 1
#
# 隔離: systemctl は PATH スタブ、unit 出力先は $TEST_TEMP。
# ============================================================

load '../helpers/common-setup'

setup() {
  _bats_common_setup
  CALLS="$TEST_TEMP/systemctl.calls"
  : >"$CALLS"
  make_stub_bin systemctl "printf 'systemctl %s\n' \"\$*\" >>'$CALLS'"
  export CCSU_SYSTEMCTL_BIN="$STUB_BIN/systemctl"
  export CCSU_SYSTEMD_UNIT_DIR="$TEST_TEMP/units"
  SCRIPT="$REPO_ROOT/bin/state-backup-timer.sh"
  SVC="$CCSU_SYSTEMD_UNIT_DIR/claudeos-state-backup.service"
  TMR="$CCSU_SYSTEMD_UNIT_DIR/claudeos-state-backup.timer"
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
}

@test "dry-run: unit 本文を表示し、何も書かない" {
  run bash "$SCRIPT" --register --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"state-backup.sh backup --keep 14 --json"* ]]
  [[ "$output" == *"OnCalendar=*-*-* 03:30:00"* ]]
  [[ "$output" == *"Persistent=true"* ]]
  [ ! -e "$CCSU_SYSTEMD_UNIT_DIR" ]
  [ ! -s "$CALLS" ]
}

@test "--register: unit を生成し daemon-reload → enable --now timer を呼ぶ" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  [ -f "$SVC" ]
  [ -f "$TMR" ]
  grep -q -- "daemon-reload" "$CALLS"
  grep -q -- "enable --now claudeos-state-backup.timer" "$CALLS"
}

@test "ExecStart は state-backup.sh backup を呼ぶ" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  grep -E '^ExecStart=' "$SVC" | grep -q "state-backup.sh backup"
}

@test "--keep が ExecStart に反映される" {
  run bash "$SCRIPT" --register --keep 3
  [ "$status" -eq 0 ]
  grep -E '^ExecStart=' "$SVC" | grep -q -- "--keep 3"
}

@test "--keep が数値でなければ exit 2" {
  run bash "$SCRIPT" --register --keep lots
  [ "$status" -eq 2 ]
}

@test "--on-calendar に改行を入れると exit 2" {
  run bash "$SCRIPT" --register --on-calendar $'*-*-* 03:30:00\nExecStart=/bin/evil'
  [ "$status" -eq 2 ]
  [[ "$output" == *"改行"* ]]
}

@test "--mirror が ExecStart に反映される（別デバイスへの複製）" {
  run bash "$SCRIPT" --register --mirror /mnt/storage/dd-backups/claudeos-state
  [ "$status" -eq 0 ]
  grep -E '^ExecStart=' "$SVC" | grep -q -- "--mirror /mnt/storage/dd-backups/claudeos-state"
}

@test "--mirror を指定しなければ ExecStart に含まれない" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  ! grep -E '^ExecStart=' "$SVC" | grep -q -- "--mirror"
}

@test "--on-calendar を指定すると timer に反映される" {
  run bash "$SCRIPT" --register --on-calendar '*-*-* 04:00:00'
  [ "$status" -eq 0 ]
  grep -q '^OnCalendar=\*-\*-\* 04:00:00' "$TMR"
}

@test "--unregister: disable --now して unit を削除する" {
  run bash "$SCRIPT" --register
  [ "$status" -eq 0 ]
  run bash "$SCRIPT" --unregister
  [ "$status" -eq 0 ]
  grep -q -- "disable --now claudeos-state-backup.timer" "$CALLS"
  [ ! -e "$SVC" ]
  [ ! -e "$TMR" ]
}

@test "--status は list-timers / show を呼ぶ" {
  run bash "$SCRIPT" --status
  [ "$status" -eq 0 ]
  grep -q -- "list-timers claudeos-state-backup.timer" "$CALLS"
}

@test "systemctl 失敗時は exit 1" {
  make_stub_bin systemctl "exit 1"
  run bash "$SCRIPT" --register
  [ "$status" -eq 1 ]
  [[ "$output" == *"失敗"* ]]
}
