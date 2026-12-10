#!/usr/bin/env bats
# ============================================================
# core-healthcheck.bats — bin/core-healthcheck.sh のテスト
#
# 検証観点:
#   - 正常系は exit 0 / JSON の ok=true
#   - unit 停止・health 異常・本体不健全は FAIL (exit 1)
#   - disabled は WARN（FAIL にしない）
#   - --no-state は書かない / 既定は $CLAUDEOS_HOME/health に状態を残す
#   - --restart-if-down を指定したときだけ restart を呼ぶ（既定では呼ばない）
#   - 引数エラーは exit 2
#
# 隔離: systemctl / curl は PATH スタブ。実 systemd・実 HTTP には触れない。
# ============================================================

load '../helpers/common-setup'

# set_unit_state <unit> <property> <value>
set_unit_state() {
  mkdir -p "$TEST_TEMP/unit-state"
  printf '%s\n' "$3" >"$TEST_TEMP/unit-state/$1.$2"
}

setup() {
  _bats_common_setup
  export CLAUDEOS_HOME="$TEST_TEMP/home"
  mkdir -p "$CLAUDEOS_HOME/releases" "$TEST_TEMP/unit-state"
  printf '%s\n' '{"at":"2026-12-10T00:00:00Z","env":"production","result":"PROMOTED"}' \
    >"$CLAUDEOS_HOME/releases/promotions.jsonl"

  CALLS="$TEST_TEMP/calls.log"
  : >"$CALLS"
  export CALLS

  # systemctl スタブ: $TEST_TEMP/unit-state/<unit>.<property> があればそれを返す
  make_stub_bin systemctl '
echo "systemctl $*" >>"$CALLS"
# restart されたら active/running へ遷移させる（自己修復の成功経路を再現する）
if [ "${1:-}" = "--user" ] && [ "${2:-}" = "restart" ]; then
  unit="${3:-}"
  printf "active\n"  > "'"$TEST_TEMP"'/unit-state/$unit.ActiveState"
  printf "running\n" > "'"$TEST_TEMP"'/unit-state/$unit.SubState"
  exit 0
fi
if [ "${1:-}" = "--user" ] && [ "${2:-}" = "show" ]; then
  unit="${3:-}"
  shift 3 || true
  prop=""; prev=""
  for a in "$@"; do
    if [ "$prev" = "-p" ]; then prop="$a"; fi
    prev="$a"
  done
  f="'"$TEST_TEMP"'/unit-state/$unit.$prop"
  if [ -f "$f" ]; then cat "$f"; exit 0; fi
  case "$prop" in
    ActiveState) echo active ;;
    SubState) echo running ;;
    UnitFileState) echo enabled ;;
    *) echo "" ;;
  esac
  exit 0
fi
exit 0
'

  # curl スタブ: CURL_MODE=healthy|dead|unhealthy
  make_stub_bin curl '
echo "curl $*" >>"$CALLS"
mode="${CURL_MODE:-healthy}"
want_code=0
for a in "$@"; do
  case "$a" in *"%{http_code}"*) want_code=1 ;; esac
done
case "$mode" in
  dead)
    [ "$want_code" -eq 1 ] && { printf "000"; exit 0; }
    exit 7
    ;;
  unhealthy)
    if [ "$want_code" -eq 1 ]; then printf "200"; exit 0; fi
    printf "%s" "{\"ok\":false,\"detail\":\"broken\"}"
    exit 0
    ;;
  *)
    if [ "$want_code" -eq 1 ]; then printf "200"; exit 0; fi
    printf "%s" "{\"ok\":true,\"status\":\"ok\",\"commit\":\"aaaaaaa\"}"
    exit 0
    ;;
esac
'

  export CORE_HC_SYSTEMCTL="$STUB_BIN/systemctl"
  export CORE_HC_CURL="$STUB_BIN/curl"
  SCRIPT="$REPO_ROOT/bin/core-healthcheck.sh"

  # 既定の ExecStart（interpreter 実在チェック用）。存在する bash を指す。
  local _bash_bin
  _bash_bin="$(command -v bash)"
  for _u in claudeos-web-startup.service claude-startuptools-dashboard.service \
    claudeos-web-startup-stg.service claude-startuptools-dashboard-stg.service \
    claude-startuptools-ttyd.service; do
    set_unit_state "$_u" ExecStart "{ path=$_bash_bin ; argv[]=bash ; ignore_errors=no ; }"
  done
}

teardown() { _bats_common_teardown; }

@test "--help: 使い方を表示して exit 0" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"core-healthcheck.sh"* ]]
  [[ "$output" == *"--restart-if-down"* ]]
}

@test "不明な引数は exit 2" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"不明な引数"* ]]
}

@test "--timeout が数値でなければ exit 2" {
  run bash "$SCRIPT" --timeout abc
  [ "$status" -eq 2 ]
  [[ "$output" == *"--timeout"* ]]
}

@test "正常系: exit 0 で JSON の ok=true" {
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 0 ]
  [[ "$output" == *'"ok":true'* ]]
  [[ "$output" == *'"failed":0'* ]]
  [[ "$output" == *'"warnings":0'* ]]
  [[ "$output" == *'"checks":22'* ]]
}

@test "interpreter が無ければ FAIL (exit 1) — 203/EXEC の再現" {
  set_unit_state claudeos-web-startup.service ExecStart \
    '{ path=/nonexistent/node ; argv[]=node ; ignore_errors=no ; }'
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 1 ]
  [[ "$output" == *"203/EXEC"* ]]
}

@test "unit が落ちていれば FAIL (exit 1)" {
  set_unit_state claudeos-web-startup.service ActiveState inactive
  set_unit_state claudeos-web-startup.service SubState dead
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 1 ]
  [[ "$output" == *'"ok":false'* ]]
  [[ "$output" == *"落ちています"* ]]
}

@test "health が 000 なら FAIL (exit 1)" {
  export CURL_MODE=dead
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 1 ]
  [[ "$output" == *"200 期待"* ]]
}

@test "health が 200 でも本体が不健全なら FAIL (exit 1)" {
  export CURL_MODE=unhealthy
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 1 ]
  [[ "$output" == *"本体が不健全"* ]]
}

@test "disabled は WARN で exit 0 のまま" {
  set_unit_state claudeos-web-startup.service UnitFileState disabled
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 0 ]
  [[ "$output" == *"再起動後に戻りません"* ]]
}

@test "既定では restart を呼ばない" {
  set_unit_state claudeos-web-startup.service ActiveState inactive
  set_unit_state claudeos-web-startup.service SubState dead
  run bash "$SCRIPT" --no-state
  [ "$status" -eq 1 ]
  ! grep -q "restart" "$CALLS"
}

@test "--restart-if-down を指定したときだけ restart を呼ぶ" {
  set_unit_state claudeos-web-startup.service ActiveState inactive
  set_unit_state claudeos-web-startup.service SubState dead
  run bash "$SCRIPT" --no-state --restart-if-down
  grep -q -- "--user restart claudeos-web-startup.service" "$CALLS"
}

@test "--restart-if-down で復帰したら WARN 扱いで exit 0（自己修復は失敗にしない）" {
  set_unit_state claudeos-web-startup.service ActiveState inactive
  set_unit_state claudeos-web-startup.service SubState dead
  run bash "$SCRIPT" --json --no-state --restart-if-down
  [ "$status" -eq 0 ]
  [[ "$output" == *"restart して復帰"* ]]
  [[ "$output" == *'"failed":0'* ]]
  [[ "$output" == *'"warnings":1'* ]]
}

@test "--no-state では状態ファイルを書かない" {
  run bash "$SCRIPT" --no-state
  [ ! -e "$CLAUDEOS_HOME/health/core-healthcheck.json" ]
}

@test "既定では状態ファイルを書く" {
  run bash "$SCRIPT"
  [ -f "$CLAUDEOS_HOME/health/core-healthcheck.json" ]
  grep -q '"ok":true' "$CLAUDEOS_HOME/health/core-healthcheck.json"
}

@test "昇格台帳が無ければ WARN" {
  rm -f "$CLAUDEOS_HOME/releases/promotions.jsonl"
  run bash "$SCRIPT" --json --no-state
  [ "$status" -eq 0 ]
  [[ "$output" == *"昇格台帳がありません"* ]]
}
