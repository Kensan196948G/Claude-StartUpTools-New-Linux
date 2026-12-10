# ClaudeOS 状態データの退避と復元（実測 2026-12-10）

対象: `state.json` / `config/config.json` / `releases/promotions.jsonl` / 品質ワークベンチの `data.json`。
いずれも **`.gitignore` 対象**（または Git 管理外）で、Git からは復元できない。2026-11-28 の障害では
「落ちたこと」だけでなく「**戻せない状態**」が最大の弱点だった。

## 0. 前提

| ファイル | 役割 | モード | Git |
|---|---|---|---|
| `<repo>/state.json` | 実行状態（デプロイ準備・保守モード等） | 0644 | 管理外 |
| `<repo>/config/config.json` | 実機設定（API キー等を含む） | 0600 | 管理外 |
| `$CLAUDEOS_HOME/releases/promotions.jsonl` | 昇格・切戻しの台帳 | 0600 | 管理外 |
| `$DSH_HOME/dsh-qa/data.json` | 品質ワークベンチの業務データ（約 2.1 MB） | 0600 | 管理外 |

退避先: `$CLAUDEOS_HOME/backups/state/`（`CLAUDEOS_HOME` 未指定なら `~/.claudeos`）

## 1. 手動で退避する

```bash
bash bin/state-backup.sh backup --json
bash bin/state-backup.sh list            # 新しい順・鮮度・sha256 先頭 12 桁
```

- 生成物: `claudeos-state-<UTC>.tar.gz` と `.sha256`、鮮度用の `last-backup.json`
- アーカイブ内は **連番ファイル + `manifest.json`**。絶対パスを持たない（復元時の path traversal を排除）
- `--keep N` で保持世代（既定 14 / `0` は削除しない）

### 外部コピー（別デバイス）

同一ホスト内の退避だけでは、ディスク障害で両方失う。**別デバイス**を指定して複製する。

```bash
bash bin/state-backup.sh backup --mirror /mnt/storage/dd-backups/claudeos-state --json
```

- 複製後に**複製側を読み直して sha256 を照合**する（コピー中の破損を検出）
- 複製に失敗したら **exit 1**（ローカル退避は残す＝可視化する）
- 保持世代は複製側にも同じ `--keep` を適用
- `CCSU_BACKUP_MIRROR` 環境変数でも指定できる。`--no-mirror` で 1 回だけ無効化

実測（2026-12-10 13:45 JST）:

| 項目 | 値 |
|---|---|
| ローカル | `/home/kensan/.claudeos/backups/state`（device 66306） |
| 外部コピー | `/mnt/storage/dd-backups/claudeos-state`（device **2049** = `/dev/sda1`） |
| sha256 | ローカル最新と複製最新が**一致**（12,867 bytes） |

### オフサイト（別ホスト／クラウド）

別ディスクでもホスト全損には耐えない。`rclone` のリモートを指定すると外部へ複製する。

```bash
bash bin/state-backup.sh backup --offsite r2:<bucket>/claudeos-state --json
```

- `rclone copyto` でアーカイブと `.sha256` を送り、`rclone check --one-way` で照合する
- 失敗したら exit 1（ローカル退避と `--mirror` は残る）
- `CCSU_BACKUP_OFFSITE` でも指定可。`--no-offsite` で 1 回だけ無効化

**現状: 未設定（UNCONFIGURED）**。2026-12-10 の実測:

| リモート | 結果 |
|---|---|
| `r2:`（Cloudflare R2） | `rclone lsd` が **403 AccessDenied**（バケット列挙は不可） |
| `audit-crypt:` / `minio:` | ルート列挙は空（書き込み可否は未確認） |
| `storage:` | ローカル領域（オフサイトではない） |

→ 実オフサイト先の確定にはバケットとトークンスコープの判断が要る（費用・権限）。
機構自体は `--offsite :local:<dir>` で検証済み（テスト 3 件・21 PASS / 1 skip）。

実測（2026-12-10 13:17 JST、サンドボックスでの経路検証）:

```
✅ 退避しました: .../claudeos-state-20261210T041703Z.tar.gz（2 ファイル / sha256=9a337e2448de…）
✅ アーカイブの sha256 が一致
✅ f1 の sha256 が一致 / f2 の sha256 が一致
✅ 復元しました: state.json -> <repo>/state.json
✅ 復元しました: config.json -> <repo>/config/config.json
RESTORE OK (内容一致・モード保持)
```

## 2. 検証する（復元前に必ず）

```bash
bash bin/state-backup.sh verify --from <archive.tar.gz> --json
```

`.sha256` と manifest の全エントリを独立に再計算する。1 つでも不一致なら exit 1。

## 3. 復元する

```bash
bash bin/state-backup.sh restore --from <archive.tar.gz> [--dry-run] [--no-safety] [--json]
```

安全弁:

1. まず `verify` と同じ検証を行い、**失敗したら復元しない**
2. 既定で**復元前の現状を自動退避**する（`--no-safety` で省略可）
3. manifest の `original` が既知の 3 対象と**完全一致**するものだけを書く（未知のパスは中止）
4. 書き込みは同一ディレクトリ内の一時ファイル + `mv`（原子的）。モードは manifest の値を適用

`--dry-run` は対象の対応表だけを表示し、一切書き込まない。

## 4. 定期実行（systemd --user timer）

```bash
bash bin/state-backup-timer.sh --register --mirror /mnt/storage/dd-backups/claudeos-state
bash bin/state-backup-timer.sh --status
bash bin/state-backup-timer.sh --unregister
```

生成 unit: `claudeos-state-backup.service` / `claudeos-state-backup.timer`

- `Persistent=true` のため、停止していた日の分は起動後に 1 回補完される
- 実行するのは `bin/state-backup.sh backup --keep N --json [--mirror DIR]` のみ（読み取り元は既存ファイル）
- unit の `ExecStart` が `state-backup.sh backup` を呼ぶことを生成時に自己検査する
- 現在の本機の設定（2026-12-10 実測）:
  `ExecStart=... state-backup.sh backup --keep 14 --json --mirror /mnt/storage/dd-backups/claudeos-state`
  次回 2026-12-11 03:30 / timer active・enabled

## 5. 障害時の判断

| 状況 | 操作 |
|---|---|
| state.json を壊した | `restore --from <直近>` |
| config.json を壊した | `restore --from <直近>`（復元前退避が自動で残る） |
| 退避が古い／無い | `list` で鮮度を確認 → `backup` を実行 → timer の登録状態を `--status` で確認 |
| アーカイブが壊れている | `verify` が exit 1 → 別世代を選ぶ（`list` で新しい順に試す） |

## 6. 既知の制約

- 外部コピー（`--mirror`）は**同一ホスト上の別ディスク**（`/dev/sda1`）である。ホスト全体の消失
  （火災・盗難・ランサムウェア）には耐えない。**オフサイト**（`--offsite`）の機構は実装済みだが、
  2026-12-10 時点で**宛先は未設定**（`r2:` は 403、他は書き込み未確認）。
- `config/config.json` には秘密が含まれ得るため、アーカイブは 0600、退避ディレクトリは 0700。
- 復元はファイル単位の置き換えであり、稼働中プロセスの再起動は行わない。
  反映には `systemctl --user restart claudeos-web-startup.service` 等が別途必要（runbook 参照）。
