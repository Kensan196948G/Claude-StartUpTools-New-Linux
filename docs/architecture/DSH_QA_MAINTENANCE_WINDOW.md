# DSH / 品質ワークベンチ 保守ウィンドウ手順（データ反映）

対象: dsh-qa プラグインの `data.json` に、稼働中インスタンスが認識しない変更を反映する。
2026-12-10 に判明した制約（下記 §1）への対処。

## 1. 前提となる制約

| 事実 | 根拠 |
|---|---|
| データは**起動時に 1 回だけ**読み込まれる | `server/index.js:29` → `store.loadStore()` |
| 以後はメモリ上の `db` を**全体保存**する | `server/store.js` の `persist()` |
| したがって別プロセスの書き込みは次の保存で**上書きされる** | 上記 2 点 |

→ 本体を止めずに外部から `data.json` を編集しても、**反映されない／消える**。
反映には「停止 → 変更 → 起動」の順が要る。

## 2. この手順が必要になる場面

- エージェント（ヘッドレス）でテストケースや計画を登録し、稼働中インスタンスへ反映したい
- `data.json` を直接メンテナンスした（破損修復・移行など）
- スキーマ移行（`schemaVersion` 変更）を伴う更新を適用した

## 3. 手順

### 3-1. 事前退避（必須）

```bash
bash bin/state-backup.sh backup \
  --mirror /mnt/storage/dd-backups/claudeos-state \
  --json
bash bin/state-backup.sh list
```

- 4 対象（state.json / config.json / promotions.jsonl / dsh-qa data.json）が 1 世代に入る
- `sha256` と `last-backup.json` を確認する。ここで失敗したら**先へ進まない**

### 3-2. 停止

```bash
systemctl --user stop deepseek-harness-webui.service   # 実際の unit 名は環境で確認する
systemctl --user is-active deepseek-harness-webui.service   # inactive を確認
```

- 停止すると**実行中のエージェントセッションは切れる**（この手順は人間の監督下で行う）
- 停止中は 品質ワークベンチ の UI は使えない

### 3-3. 変更の適用

- ヘッドレスで QA セッションを起動し、ツール（`testcase_add` など）で登録する
- または `data.json` を直接編集する（**停止中のみ可**。編集前に 3-1 の退避が必須）
- 編集した場合は JSON 妥当性を確認する: `node -e 'JSON.parse(require("fs").readFileSync(P,"utf8"))'`

### 3-4. 起動と検証

```bash
systemctl --user start deepseek-harness-webui.service
curl -s http://127.0.0.1:28899/api/app-info | head -c 200
curl -s http://127.0.0.1:28899/api/projects | jq 'length'
```

- 追加した項目が API（＝メモリ上の状態）から**見えること**を確認する
- 見えない場合は 3-2 に戻る（起動時に読めていない＝パスかスキーマの問題）

### 3-5. 失敗時の戻し

```bash
bash bin/state-backup.sh restore --from ~/.claudeos/backups/state/<最新>.tar.gz
systemctl --user restart deepseek-harness-webui.service
```

- `restore` は検証 → 復元前の自動退避 → 原子的置換の順で動く
- 復元後は 3-4 の検証をやり直す

## 4. やってはいけないこと

- 稼働中に `data.json` を直接編集する（次の保存で消える／競合する）
- 退避を取らずに停止する
- 停止中に他の操作（別セッションの起動など）を並行させる

## 5. 記録

実施したら以下を残す。

| 項目 | 例 |
|---|---|
| 実施日時 | 2026-12-10 15:00 JST |
| 停止時間 | 3 分 |
| 変更内容 | testcase_add 3 件（TC-07/10/50 の改訂版） |
| 使用した退避 | `claudeos-state-20261210T051529Z.tar.gz`（sha256 先頭 12 桁） |
| 検証結果 | `/api/projects` で件数 +3 を確認 |
| 戻し可否 | 退避から復元可能 |
