#!/usr/bin/env bash
# ============================================================
# state-backup.sh — ClaudeOS の Git 管理外データを退避・復元する
#
# 目的: state.json / config/config.json / promotions.jsonl は .gitignore 対象で、
#       失うと復元できない。2026-11-28 の障害では「戻せない状態」が最大の弱点だった
#       （runbook §7）。ここで世代付きの退避と、検証付きの復元を提供する。
#
# 使い方:
#   state-backup.sh backup [--keep N] [--mirror DIR] [--offsite REMOTE] [--dry-run] [--json]
#   state-backup.sh list [--json]
#   state-backup.sh verify <file> [--json]
#   state-backup.sh restore --from <file> [--no-safety] [--dry-run] [--json]
#
#   backup    3 種のファイル（存在するものだけ）を tar.gz にまとめ、.sha256 を併置する
#   list      退避の一覧（新しい順）と鮮度を表示する
#   verify    .sha256 とアーカイブの内容（manifest・各ファイル）を独立に再計算して照合する
#   restore   検証してから復元する。既定で復元前の現状を自動退避する（--no-safety で省略）
#
#   退避先: $CLAUDEOS_HOME/backups/state/claudeos-state-<UTC>.tar.gz
#   外部コピー: --mirror DIR（または CCSU_BACKUP_MIRROR）。**別デバイス**を指定する。
#               同一ホスト内だけではディスク障害で両方失うため。複製後に sha256 を照合し、
#               失敗したら exit 1（ローカル退避は残す）。
#   オフサイト: --offsite <rclone-remote:path>（または CCSU_BACKUP_OFFSITE）。別ホスト/クラウド。
#               `rclone check` で照合し、失敗したら exit 1。未設定なら何もしない
#               （未設定を「整備済み」と見なさない）。
#   保持:   --keep N（既定 14 世代。0 は無限ではなく「削除しない」。複製側も同じ）
#
# 安全:
#   - アーカイブ内は連番ファイル + manifest.json で、**絶対パスを持たない**
#     （tar の path traversal を復元時に使わない）。
#   - restore は manifest の original が既知の対象と完全一致するものだけを書く。
#   - 書き込みは同一ディレクトリ内の一時ファイル + mv（原子的）。モードは元ファイルに合わせる。
#   - 失敗しても既存ファイルを壊さない（途中で中止する）。
#
# exit: 0 成功 / 1 実行エラー / 2 引数エラー
# ============================================================

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/../lib/common.sh"

SB_HOME="${CLAUDEOS_HOME:-$HOME/.claudeos}"
SB_BACKUP_DIR="$SB_HOME/backups/state"
SB_KEEP=14
SB_JSON=0
SB_DRY_RUN=0
SB_NO_SAFETY=0
SB_FROM=""
SB_ACTION=""
# 外部コピー先（別ディスク/別ホスト）。未設定なら複製しない。
# 同一ホスト内の退避だけではディスク障害で両方失うため、別デバイスを指定する。
SB_MIRROR="${CCSU_BACKUP_MIRROR:-}"
SB_NO_MIRROR=0
# オフサイト先（別ホスト/クラウド）。rclone のリモート指定（例: r2:bucket/claudeos-state）。
# 未設定なら何もしない。未設定を「整備済み」と見なさない。
SB_OFFSITE="${CCSU_BACKUP_OFFSITE:-}"
SB_NO_OFFSITE=0

_usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

sb__require_value() {
  local opt="$1" value="${2:-}"
  if [[ -z "$value" ]]; then
    log_error "$opt には値が必要です"
    exit 2
  fi
}

# sb__targets — 退避対象（元パス|ラベル|モード）
#   CCSU_STATE_BACKUP_TARGETS があればそれを優先する（bats が実ファイルを触らないため）。
sb__targets() {
  if [[ -n "${CCSU_STATE_BACKUP_TARGETS:-}" ]]; then
    printf '%s\n' "$CCSU_STATE_BACKUP_TARGETS"
    return 0
  fi
  cat <<EOF
$REPO_ROOT/state.json|state.json|0644
$REPO_ROOT/config/config.json|config.json|0600
$SB_HOME/releases/promotions.jsonl|promotions.jsonl|0600
${DSH_HOME:-$HOME/.dsh}/dsh-qa/data.json|dsh-qa-data.json|0600
EOF
}

sb__now_utc() { date -u +%Y%m%dT%H%M%SZ; }
sb__sha256() { sha256sum "$1" | awk '{print $1}'; }

# sb__emit_json <payload> — 最終行に 1 行 JSON
sb__emit_json() {
  [[ "$SB_JSON" -eq 1 ]] && printf '%s\n' "$1"
  return 0
}

# sb__last_backup_file — 鮮度判定用のメタ
sb__last_backup_file() { printf '%s/last-backup.json' "$SB_BACKUP_DIR"; }

# ----------------------------------------------------------------------------
# backup
# ----------------------------------------------------------------------------
sb__backup() {
  local ts staging manifest file label mode dest size_ok=0 archive tmp sums sha
  ts="$(sb__now_utc)"
  mkdir -p "$SB_BACKUP_DIR"
  chmod 700 "$SB_HOME/backups" "$SB_BACKUP_DIR" 2>/dev/null || true

  archive="$SB_BACKUP_DIR/claudeos-state-$ts.tar.gz"
  if [[ -e "$archive" ]]; then
    log_error "同名の退避が既にあります: $archive"
    exit 1
  fi

  staging="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$staging'" EXIT

  manifest="$staging/manifest.json"
  printf '{"schema":"claudeos.state-backup/v1","created_at":"%s","repo_root":"%s","files":[' \
    "$ts" "$REPO_ROOT" >"$manifest"

  local first=1 idx=0
  local staged_lines=()
  while IFS='|' read -r file label mode; do
    [[ -f "$file" ]] || continue
    idx=$((idx + 1))
    cp -p "$file" "$staging/f$idx"
    sha="$(sb__sha256 "$file")"
    size="$(stat -c '%s' "$file")"
    if [[ "$first" -eq 0 ]]; then printf ',' >>"$manifest"; fi
    first=0
    printf '{"original":"%s","label":"%s","staged":"f%d","mode":"%s","size":%s,"sha256":"%s"}' \
      "$file" "$label" "$idx" "$mode" "$size" "$sha" >>"$manifest"
    staged_lines+=("f$idx")
    size_ok=$((size_ok + 1))
  done < <(sb__targets)
  printf ']}\n' >>"$manifest"

  if [[ "$size_ok" -eq 0 ]]; then
    log_error "退避対象が 1 つも存在しません（state.json / config.json / promotions.jsonl）"
    exit 1
  fi

  if [[ "$SB_DRY_RUN" -eq 1 ]]; then
    log_info "dry-run: 書き込みません"
    printf '退避先: %s\n' "$archive"
    printf '対象: %d 件\n' "$size_ok"
    jq -c '.files[] | {label,size,sha256}' "$manifest" 2>/dev/null || true
    sb__emit_json "$(printf '{"ok":true,"dryRun":true,"files":%d}' "$size_ok")"
    return 0
  fi

  tmp="$archive.tmp.$$"
  tar -czf "$tmp" -C "$staging" manifest.json "${staged_lines[@]}"
  sha="$(sb__sha256 "$tmp")"
  printf '%s  %s\n' "$sha" "$(basename "$archive")" >"$archive.sha256.tmp"
  mv -f "$tmp" "$archive"
  mv -f "$archive.sha256.tmp" "$archive.sha256"
  chmod 600 "$archive" "$archive.sha256"

  printf '{"at":"%s","file":"%s","sha256":"%s","files":%d,"bytes":%s}\n' \
    "$ts" "$(basename "$archive")" "$sha" "$size_ok" "$(stat -c '%s' "$archive")" \
    >"$(sb__last_backup_file)"
  chmod 600 "$(sb__last_backup_file)"

  sb__prune

  log_ok "退避しました: $archive（$size_ok ファイル / sha256=${sha:0:12}…）"

  # 外部コピー（別ディスク/別ホスト）。失敗してもローカル退避は残すが、exit 1 で可視化する。
  local mirror_ok=1 mirror_file=""
  if [[ -n "$SB_MIRROR" && "$SB_NO_MIRROR" -eq 0 ]]; then
    if sb__mirror_archive "$archive" "$sha"; then
      mirror_file="$(basename "$archive")"
    else
      mirror_ok=0
    fi
  fi

  # オフサイト（別ホスト/クラウド）。rclone 経由。未設定なら何もしない。
  local offsite_ok=1
  if [[ -n "$SB_OFFSITE" && "$SB_NO_OFFSITE" -eq 0 ]]; then
    if sb__offsite_archive "$archive"; then :; else offsite_ok=0; fi
  fi

  sb__emit_json "$(printf '{"ok":%s,"file":"%s","sha256":"%s","files":%d,"mirror":"%s","offsite":"%s"}' \
    "$([[ "$mirror_ok" -eq 1 && "$offsite_ok" -eq 1 ]] && echo true || echo false)" \
    "$(basename "$archive")" "$sha" "$size_ok" "${SB_MIRROR:-}" "${SB_OFFSITE:-}")"
  [[ "$mirror_ok" -eq 1 && "$offsite_ok" -eq 1 ]] || exit 1
  return 0
}

# sb__offsite_archive <archive> — rclone で別ホスト/クラウドへ複製し、内容を照合する
#   rclone のリモート仕様（例: r2:bucket/path, :local:/tmp/x）を受ける。
sb__offsite_archive() {
  local archive="$1" name dest
  name="$(basename "$archive")"
  if ! command -v rclone >/dev/null 2>&1; then
    log_error "rclone がありません（オフサイト複製に必要）"
    return 1
  fi
  dest="$SB_OFFSITE/$name"
  if ! rclone copyto --quiet "$archive" "$dest" 2>/dev/null; then
    log_error "オフサイト複製に失敗しました: $dest"
    return 1
  fi
  if ! rclone copyto --quiet "$archive.sha256" "$dest.sha256" 2>/dev/null; then
    log_error "オフサイト複製（sha256）に失敗しました: $dest.sha256"
    return 1
  fi
  # 転送後に内容を照合する。rclone check はディレクトリ比較なので、
  # アーカイブのあるディレクトリを source にして対象ファイルだけに絞る。
  # （バックエンドがハッシュ非対応なら rclone がサイズ比較へ落ちる）
  if ! rclone check --quiet --one-way --include "$name" "$(dirname "$archive")" "$SB_OFFSITE" 2>/dev/null; then
    log_error "オフサイト複製の照合に失敗しました: $dest"
    return 1
  fi
  log_ok "オフサイト複製しました: $dest"
  return 0
}

# sb__mirror_archive <archive> <sha256> — 別デバイスへ複製し、複製側の sha256 を照合する
sb__mirror_archive() {
  local archive="$1" sha="$2" dest tmp
  if [[ ! -d "$SB_MIRROR" ]]; then
    log_error "外部コピー先がありません: $SB_MIRROR"
    return 1
  fi
  if [[ ! -w "$SB_MIRROR" ]]; then
    log_error "外部コピー先に書き込めません: $SB_MIRROR"
    return 1
  fi
  dest="$SB_MIRROR/$(basename "$archive")"
  tmp="$dest.tmp.$$"
  if ! cp "$archive" "$tmp" 2>/dev/null; then
    log_error "外部コピーに失敗しました: $dest"
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  # 複製側を読み直して照合する（コピー中の破損を検出する）
  if [[ "$(sb__sha256 "$tmp")" != "$sha" ]]; then
    log_error "外部コピーの sha256 が一致しません: $dest"
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  mv -f "$tmp" "$dest"
  chmod 600 "$dest" 2>/dev/null || true
  printf '%s  %s\n' "$sha" "$(basename "$archive")" >"$dest.sha256"
  chmod 600 "$dest.sha256" 2>/dev/null || true
  log_ok "外部コピーしました: $dest"
  sb__mirror_prune "$SB_MIRROR"
  return 0
}

# sb__mirror_prune <dir> — 複製側も同じ保持世代で刈る
sb__mirror_prune() {
  local dir="$1" keep="$SB_KEEP" files=() old
  [[ "$keep" -eq 0 ]] && return 0
  mapfile -t files < <(find "$dir" -maxdepth 1 -name 'claudeos-state-*.tar.gz' -printf '%T@ %p\n' 2>/dev/null |
    sort -rn | awk '{print $2}')
  [[ "${#files[@]}" -le "$keep" ]] && return 0
  for old in "${files[@]:$keep}"; do
    rm -f "$old" "$old.sha256"
  done
}

# sb__prune — 保持世代を超えた古い退避を消す（--keep 0 は削除しない）
sb__prune() {
  local keep="$SB_KEEP" files=() old
  [[ "$keep" -eq 0 ]] && return 0
  mapfile -t files < <(find "$SB_BACKUP_DIR" -maxdepth 1 -name 'claudeos-state-*.tar.gz' -printf '%T@ %p\n' 2>/dev/null |
    sort -rn | awk '{print $2}')
  if [[ "${#files[@]}" -le "$keep" ]]; then return 0; fi
  for old in "${files[@]:$keep}"; do
    rm -f "$old" "$old.sha256"
    log_info "古い退避を削除: $(basename "$old")"
  done
}

# ----------------------------------------------------------------------------
# list
# ----------------------------------------------------------------------------
sb__list() {
  local files=() f n=0
  mapfile -t files < <(find "$SB_BACKUP_DIR" -maxdepth 1 -name 'claudeos-state-*.tar.gz' -printf '%T@ %p\n' 2>/dev/null |
    sort -rn | awk '{print $2}')
  if [[ "${#files[@]}" -eq 0 ]]; then
    log_warn "退避がありません: $SB_BACKUP_DIR"
    sb__emit_json '{"ok":false,"count":0,"reason":"NO_BACKUP"}'
    return 1
  fi
  log_info "退避一覧（新しい順）: $SB_BACKUP_DIR"
  for f in "${files[@]}"; do
    n=$((n + 1))
    printf '  %2d) %s  %8s bytes  %s  %s\n' "$n" "$(basename "$f")" \
      "$(stat -c '%s' "$f")" "$(stat -c '%y' "$f" | cut -d. -f1)" "$(sb__sha256 "$f" | cut -c1-12)"
  done
  if [[ -f "$(sb__last_backup_file)" ]]; then
    log_info "最終退避: $(jq -r '.at' "$(sb__last_backup_file)" 2>/dev/null || echo UNKNOWN)"
  fi
  sb__emit_json "$(printf '{"ok":true,"count":%d,"newest":"%s"}' "$n" "$(basename "${files[0]}")")"
}

# ----------------------------------------------------------------------------
# verify <file>
# ----------------------------------------------------------------------------
sb__verify() {
  local file="$1" expect actual staging rc=0 entry
  [[ -f "$file" ]] || { log_error "見つかりません: $file"; exit 1; }
  if [[ -f "$file.sha256" ]]; then
    expect="$(awk '{print $1}' "$file.sha256")"
    actual="$(sb__sha256 "$file")"
    if [[ "$expect" == "$actual" ]]; then
      log_ok "アーカイブの sha256 が一致 ($actual)"
    else
      log_error "sha256 不一致: expected=$expect actual=$actual"
      rc=1
    fi
  else
    log_warn "sha256 サイドカーがありません（照合を省略）: $file.sha256"
  fi

  staging="$(mktemp -d)"
  if ! tar -xzf "$file" -C "$staging" 2>/dev/null; then
    log_error "アーカイブを展開できません: $file"
    rm -rf "$staging"
    exit 1
  fi
  if [[ ! -f "$staging/manifest.json" ]]; then
    log_error "manifest.json がありません: $file"
    rm -rf "$staging"
    exit 1
  fi
  while IFS=$'\t' read -r entry; do
    [[ -z "$entry" ]] && continue
    local staged="${entry%%|*}" want_sha="${entry##*|}" got
    if [[ ! -f "$staging/$staged" ]]; then
      log_error "manifest の $staged がアーカイブ内にありません"
      rc=1
      continue
    fi
    got="$(sb__sha256 "$staging/$staged")"
    if [[ "$got" == "$want_sha" ]]; then
      log_ok "$staged の sha256 が一致"
    else
      log_error "$staged の sha256 不一致: expected=$want_sha actual=$got"
      rc=1
    fi
  done < <(jq -r '.files[] | "\(.staged)|\(.sha256)"' "$staging/manifest.json")
  rm -rf "$staging"
  sb__emit_json "$(printf '{"ok":%s,"file":"%s"}' "$([[ "$rc" -eq 0 ]] && echo true || echo false)" "$(basename "$file")")"
  return "$rc"
}

# ----------------------------------------------------------------------------
# restore --from <file>
# ----------------------------------------------------------------------------
sb__restore() {
  local file="$SB_FROM" staging label original mode staged want_sha got tmp
  [[ -f "$file" ]] || { log_error "見つかりません: $file"; exit 1; }
  if ! sb__verify "$file" >/dev/null 2>&1; then
    log_error "検証に失敗したため復元しません: $file"
    exit 1
  fi

  # 復元前の現状を必ず退避する（失敗したら復元しない）
  if [[ "$SB_NO_SAFETY" -eq 0 && "$SB_DRY_RUN" -eq 0 ]]; then
    log_info "復元前の現状を退避します"
    SB_JSON=0 sb__backup
  fi

  if [[ "$SB_DRY_RUN" -eq 1 ]]; then
    log_info "dry-run: 復元しません（対象の表示のみ）"
    local _m
    _m="$(mktemp)"
    tar -xzOf "$file" manifest.json >"$_m" 2>/dev/null || true
    jq -r '.files[] | "  \(.label)  <-  \(.original)"' "$_m" 2>/dev/null || true
    rm -f "$_m"
    sb__emit_json '{"ok":true,"dryRun":true}'
    return 0
  fi

  staging="$(mktemp -d)"
  trap "rm -rf '$staging'" EXIT
  tar -xzf "$file" -C "$staging"

  while IFS=$'\t' read -r original label mode staged want_sha; do
    # 既知の対象（完全一致）だけを復元する
    if ! sb__targets | awk -F'|' '{print $1}' | grep -qxF "$original"; then
      log_error "未知の復元先のため中止します: $original"
      exit 1
    fi
    got="$(sb__sha256 "$staging/$staged")"
    if [[ "$got" != "$want_sha" ]]; then
      log_error "$label の sha256 が manifest と一致しません（中止）"
      exit 1
    fi
    mkdir -p "$(dirname "$original")"
    tmp="$original.tmp.restore.$$"
    cp "$staging/$staged" "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$original"
    log_ok "復元しました: $label -> $original"
  done < <(jq -r '.files[] | "\(.original)\t\(.label)\t\(.mode)\t\(.staged)\t\(.sha256)"' "$staging/manifest.json")

  sb__emit_json '{"ok":true,"restored":true}'
  log_ok "復元が完了しました（元のファイルは復元前退避に残っています）"
}

# ----------------------------------------------------------------------------
# 引数
# ----------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    backup | list | verify | restore)
      if [[ -n "$SB_ACTION" && "$SB_ACTION" != "$1" ]]; then
        log_error "アクションは 1 つだけ指定できます ($SB_ACTION と $1)"
        exit 2
      fi
      SB_ACTION="$1"
      shift
      ;;
    --keep) sb__require_value "--keep" "${2:-}"; SB_KEEP="$2"; shift 2 ;;
    --from) sb__require_value "--from" "${2:-}"; SB_FROM="$2"; shift 2 ;;
    --mirror) sb__require_value "--mirror" "${2:-}"; SB_MIRROR="$2"; shift 2 ;;
    --no-mirror) SB_NO_MIRROR=1; shift ;;
    --offsite) sb__require_value "--offsite" "${2:-}"; SB_OFFSITE="$2"; shift 2 ;;
    --no-offsite) SB_NO_OFFSITE=1; shift ;;
    --dry-run) SB_DRY_RUN=1; shift ;;
    --json) SB_JSON=1; shift ;;
    --no-safety) SB_NO_SAFETY=1; shift ;;
    -h | --help) _usage; exit 0 ;;
    *)
      log_error "不明な引数: $1"
      _usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$SB_ACTION" ]]; then
  log_error "アクション (backup / list / verify / restore) を指定してください"
  exit 2
fi

if [[ ! "$SB_KEEP" =~ ^[0-9]+$ ]]; then
  log_error "--keep は 0 以上の整数が必要です: $SB_KEEP"
  exit 2
fi

case "$SB_ACTION" in
  backup) sb__backup ;;
  list) sb__list ;;
  verify)
    [[ -n "$SB_FROM" ]] || {
      log_error "verify には --from <file> が必要です"
      exit 2
    }
    sb__verify "$SB_FROM"
    ;;
  restore)
    [[ -n "$SB_FROM" ]] || {
      log_error "restore には --from <file> が必要です"
      exit 2
    }
    sb__restore
    ;;
esac
