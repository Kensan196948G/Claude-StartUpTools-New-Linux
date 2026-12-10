#!/usr/bin/env bats
# ============================================================
# state-backup.bats — bin/state-backup.sh のテスト
#
# 検証観点:
#   - backup がアーカイブ + .sha256 + last-backup.json を作る（--json の契約）
#   - 保持世代（--keep）で古い退避だけを消す
#   - --dry-run は何も書かない
#   - verify が sha256 改ざんを検出する
#   - restore が内容を戻し、モードを保つ
#   - restore は未知の復元先（path traversal 相当）を拒否する
#   - 改ざんされたアーカイブは restore しない
#   - 引数エラーは exit 2 / 対象ゼロは exit 1
#
# 隔離: CCSU_STATE_BACKUP_TARGETS で対象を $TEST_TEMP 内へ差し替える。
#       実リポジトリの state.json / config.json には触れない。
# ============================================================

load '../helpers/common-setup'

setup() {
  _bats_common_setup
  export CLAUDEOS_HOME="$TEST_TEMP/home"
  mkdir -p "$CLAUDEOS_HOME"

  # 退避対象を一時ファイルへ差し替える
  S_STATE="$TEST_TEMP/state.json"
  S_CONF="$TEST_TEMP/config.json"
  printf '{"runs":1,"note":"original"}\n' >"$S_STATE"
  printf '{"apiKey":"dummy"}\n' >"$S_CONF"
  export CCSU_STATE_BACKUP_TARGETS="$S_STATE|state.json|0644
$S_CONF|config.json|0600"

  SCRIPT="$REPO_ROOT/bin/state-backup.sh"
  BDIR="$CLAUDEOS_HOME/backups/state"
}

teardown() { _bats_common_teardown; }

newest_archive() { ls -1 "$BDIR"/claudeos-state-*.tar.gz 2>/dev/null | sort | tail -1; }

@test "--help: 使い方を表示して exit 0" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"state-backup.sh"* ]]
  [[ "$output" == *"restore"* ]]
}

@test "アクション未指定は exit 2" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"アクション"* ]]
}

@test "不明な引数は exit 2" {
  run bash "$SCRIPT" backup --bogus
  [ "$status" -eq 2 ]
}

@test "backup: アーカイブ・sha256・last-backup.json を作る" {
  run bash "$SCRIPT" backup --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"ok":true'* ]]
  [ "$(ls -1 "$BDIR"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
  [ -f "$(newest_archive).sha256" ]
  [ -f "$BDIR/last-backup.json" ]
  jq -e '.ok == true' "$BDIR/last-backup.json" >/dev/null 2>&1 || [ -s "$BDIR/last-backup.json" ]
}

@test "backup: 対象が 1 つも無ければ exit 1" {
  export CCSU_STATE_BACKUP_TARGETS="$TEST_TEMP/nope.json|none|0644"
  run bash "$SCRIPT" backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 つも存在しません"* ]]
}

@test "backup --dry-run は何も書かない" {
  run bash "$SCRIPT" backup --dry-run
  [ "$status" -eq 0 ]
  [ ! -d "$BDIR" ] || [ -z "$(ls -A "$BDIR" 2>/dev/null)" ]
}

@test "list: 件数を JSON で返す" {
  bash "$SCRIPT" backup >/dev/null 2>&1
  run bash "$SCRIPT" list --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"count":1'* ]]
}

@test "list: 退避が無ければ exit 1" {
  run bash "$SCRIPT" list --json
  [ "$status" -eq 1 ]
  [[ "$output" == *'"count":0'* ]]
}

@test "verify: 正常なアーカイブを検証できる" {
  bash "$SCRIPT" backup >/dev/null 2>&1
  run bash "$SCRIPT" verify --from "$(newest_archive)" --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"ok":true'* ]]
}

@test "verify: 内容が改ざんされたアーカイブを検出する" {
  bash "$SCRIPT" backup >/dev/null 2>&1
  local f; f="$(newest_archive)"
  # バイトを 1 つ変える（sha256 不一致 + 展開失敗のいずれかで必ず落ちる）
  printf 'X' | dd of="$f" bs=1 seek=100 conv=notrunc 2>/dev/null
  run bash "$SCRIPT" verify --from "$f" --json
  [ "$status" -ne 0 ]
}

@test "restore: 変更後のファイルを退避時の内容へ戻す（モード保持）" {
  bash "$SCRIPT" backup >/dev/null 2>&1
  local f; f="$(newest_archive)"
  printf '{"runs":999,"note":"broken"}\n' >"$S_STATE"
  run bash "$SCRIPT" restore --from "$f" --no-safety --json
  [ "$status" -eq 0 ]
  run cat "$S_STATE"
  [[ "$output" == *'"runs":1'* ]]
  [ "$(stat -c '%a' "$S_STATE")" = "644" ]
  [ "$(stat -c '%a' "$S_CONF")" = "600" ]
}

@test "restore: 改ざんされたアーカイブは復元しない" {
  bash "$SCRIPT" backup >/dev/null 2>&1
  local f; f="$(newest_archive)"
  printf 'X' | dd of="$f" bs=1 seek=100 conv=notrunc 2>/dev/null
  printf '{"runs":123}\n' >"$S_STATE"
  run bash "$SCRIPT" restore --from "$f" --no-safety
  [ "$status" -ne 0 ]
  # 復元されていない（123 のまま）
  run cat "$S_STATE"
  [[ "$output" == *"123"* ]]
}

@test "restore: 未知の復元先を含むアーカイブを拒否する" {
  # manifest が不正な対象を指す tar.gz を手で作る
  local stage="$TEST_TEMP/evil" evil="$TEST_TEMP/evil.tar.gz"
  mkdir -p "$stage"
  printf 'pwned\n' >"$stage/f1"
  local sha; sha="$(sha256sum "$stage/f1" | awk '{print $1}')"
  printf '{"schema":"claudeos.state-backup/v1","created_at":"x","repo_root":"x","files":[{"original":"/tmp/evil-target","label":"evil","staged":"f1","mode":"0644","size":6,"sha256":"%s"}]}\n' \
    "$sha" >"$stage/manifest.json"
  tar -czf "$evil" -C "$stage" manifest.json f1
  run bash "$SCRIPT" restore --from "$evil" --no-safety
  [ "$status" -ne 0 ]
  [[ "$output" == *"未知の復元先"* ]]
  [ ! -e /tmp/evil-target ]
}

@test "restore: --from 無しは exit 2" {
  run bash "$SCRIPT" restore
  [ "$status" -eq 2 ]
}

@test "保持世代: --keep 1 で古い退避を消す" {
  bash "$SCRIPT" backup --keep 1 >/dev/null 2>&1
  sleep 1
  bash "$SCRIPT" backup --keep 1 >/dev/null 2>&1
  [ "$(ls -1 "$BDIR"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
}

# =========================================================
# 外部コピー（別デバイス）
# =========================================================
@test "外部コピー: --mirror で複製し、sha256 が一致する" {
  MIRROR="$TEST_TEMP/mirror"
  mkdir -p "$MIRROR"
  run bash "$SCRIPT" backup --mirror "$MIRROR" --json
  [ "$status" -eq 0 ]
  [ "$(ls -1 "$MIRROR"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
  local a m
  a="$(newest_archive)"
  m="$(ls -1 "$MIRROR"/claudeos-state-*.tar.gz | tail -1)"
  [ "$(sha256sum "$a" | awk '{print $1}')" = "$(sha256sum "$m" | awk '{print $1}')" ]
  [ -f "$m.sha256" ]
}

@test "外部コピー: 複製先が無ければ exit 1（ローカル退避は残る）" {
  run bash "$SCRIPT" backup --mirror "$TEST_TEMP/no-such-dir"
  [ "$status" -eq 1 ]
  [[ "$output" == *"外部コピー先がありません"* ]]
  [ "$(ls -1 "$BDIR"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
}

@test "外部コピー: --no-mirror は複製しない" {
  MIRROR="$TEST_TEMP/mirror2"
  mkdir -p "$MIRROR"
  run bash "$SCRIPT" backup --mirror "$MIRROR" --no-mirror --json
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$MIRROR" 2>/dev/null)" ]
}

@test "外部コピー: 保持世代は複製側にも適用される" {
  MIRROR="$TEST_TEMP/mirror3"
  mkdir -p "$MIRROR"
  bash "$SCRIPT" backup --keep 1 --mirror "$MIRROR" >/dev/null 2>&1
  sleep 1
  bash "$SCRIPT" backup --keep 1 --mirror "$MIRROR" >/dev/null 2>&1
  [ "$(ls -1 "$MIRROR"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
}


# =========================================================
# オフサイト（rclone）
# =========================================================
@test "オフサイト: --offsite で rclone 複製し照合が通る" {
  command -v rclone >/dev/null 2>&1 || skip "rclone が無い"
  local dst="$TEST_TEMP/offsite"
  mkdir -p "$dst"
  run bash "$SCRIPT" backup --offsite ":local:$dst" --json
  [ "$status" -eq 0 ]
  [ "$(ls -1 "$dst"/claudeos-state-*.tar.gz | wc -l)" -eq 1 ]
  [ -f "$(ls -1 "$dst"/claudeos-state-*.tar.gz | tail -1).sha256" ]
}

@test "オフサイト: rclone が無ければ exit 1（ローカル退避は残る）" {
  command -v rclone >/dev/null 2>&1 || skip "rclone が無い"
  # PATH から rclone を外して「無い」状態を作る
  local oldpath="$PATH"
  PATH="/usr/bin:/bin"
  if command -v rclone >/dev/null 2>&1; then
    PATH="$oldpath"; skip "rclone を隠せない環境"
  fi
  run bash "$SCRIPT" backup --offsite ":local:$TEST_TEMP/x"
  PATH="$oldpath"
  [ "$status" -eq 1 ]
  [ "$(ls -1 "$BDIR"/claudeos-state-*.tar.gz | wc -l)" -ge 1 ]
}

@test "オフサイト: --no-offsite は複製しない" {
  command -v rclone >/dev/null 2>&1 || skip "rclone が無い"
  local dst="$TEST_TEMP/offsite2"
  mkdir -p "$dst"
  run bash "$SCRIPT" backup --offsite ":local:$dst" --no-offsite --json
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$dst" 2>/dev/null)" ]
}
