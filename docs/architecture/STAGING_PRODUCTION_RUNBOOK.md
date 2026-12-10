# Staging / Production 昇格 Runbook（実測 2026-11-23）

対象: 本リポジトリの Web スタートアップコンソール（`scripts/web/startup-server.js`）。
設計の正本は `docs/architecture/STAGING_PRODUCTION_PROMOTION.md`。本書は**実際に実行した手順と実測値**を残す。

## 0. 前提（環境）

| 役割 | unit | port | root（起動対象） | 状態 |
|---|---|---|---|---|
| Staging コンソール | `claudeos-web-startup-stg.service` | 127.0.0.1:3742 | `~/.claudeos/releases/staging-current` → `<sha>/` | `~/.claudeos-stg` |
| Production コンソール | `claudeos-web-startup.service` | 127.0.0.1:3740 | （2026-11-23 時点: 作業ツリー直実行。§4 で artifact 化） | `~/.claudeos` |
| Production dashboard | `claude-startuptools-dashboard.service` | 127.0.0.1:3737 | 作業ツリー | `~/.claudeos` |
| Staging dashboard | `claude-startuptools-dashboard-stg.service` | 127.0.0.1:3743 | `~/.claudeos/releases/staging-current` | `~/.claudeos-stg` |
| Production terminal | `claude-startuptools-ttyd.service` | 127.0.0.1:3741 | — | — |

- 成果物（artifact）は `~/.claudeos/releases/<40桁commit>/`。`manifest.json` に per-file `sha256` と `tree_sha256` を持つ。
- Staging は**公開しない**（Cloudflare Tunnel の ingress に hostname を追加していない）。
- Staging dashboard は `bin/dashboard-service.sh --register --profile staging --root ~/.claudeos/releases/staging-current` で登録する（`HOST=127.0.0.1` / `CLAUDEOS_HOME=~/.claudeos-stg` を unit が持つ）。
- ttyd（端末ゲートウェイ）は環境非依存のため Staging には置かない（本番 3741 のみ）。
- 実機設定 `config/config.json` は git 管理外のため、成果物には含まれない。Staging は専用 env-file の `AI_STARTUP_CONFIG_PATH` で、本番と同じ実機設定を**読み取り専用**で参照する。

## 1. 成果物を作る

```bash
# 任意の worktree（origin/main を checkout したもの）で実行
git -C <worktree> checkout --detach origin/main
CLAUDEOS_HOME=$HOME/.claudeos bash <worktree>/bin/release-build.sh --ref origin/main --json
```

実測（2026-11-23 10:35 JST）:

```
{"ok":true,"commit":"1a96ace2f7a961c2076542716f87b35143c4ad69",
 "dir":"/home/kensan/.claudeos/releases/1a96ace2f7a961c2076542716f87b35143c4ad69",
 "tree_sha256":"68c1f61a1841d170a5e29314026398087ed028d1047d3032690219ee37fb7092",
 "file_count":1046}
```

### 1-2. 成果物を独立検証する

```bash
bash scripts/release/verify-artifact.sh <40hex|release-dir> [--json] [--strict]
```

manifest を読み直し、全ファイルの sha256・size・`tree_sha256` を独立に再計算する（昇格側とは別実装）。
欠落は FAIL、manifest に無い余剰は既定 WARN（`--strict` で FAIL）。実測（2026-11-23）: `b0e4c4c9`
1064 files / tree `40e2c1fd…` を含む 4 世代すべて OK、1064 files で 1.1 秒。

## 2. Staging を起動する（初回）

初回は symlink が無いため、unit 登録 → 昇格の順に実行する（登録直後は unit が auto-restart になるが、直後の昇格で復帰する）。

```bash
# 2-1. unit を登録（bind は 127.0.0.1:3742 固定、CLAUDEOS_HOME=~/.claudeos-stg）
bash <worktree>/bin/web-startup-service.sh --register --profile staging \
  --root "$HOME/.claudeos/releases/staging-current"

# 2-2. symlink を張り替えて restart + health 確認
CLAUDEOS_HOME=$HOME/.claudeos bash <worktree>/bin/release-promote.sh \
  --env staging --release 1a96ace2f7a961c2076542716f87b35143c4ad69
```

実測（2026-11-23 10:35 JST）:

| 項目 | 結果 |
|---|---|
| unit | `ActiveState=active` / `SubState=running` / `MainPID=2502750` / `NRestarts=3`（symlink 作成前の auto-restart 回数） |
| ExecStart | `node /home/kensan/.claudeos/releases/staging-current/scripts/web/startup-server.js --port 3742 --host 127.0.0.1` |
| WorkingDirectory | `/home/kensan/.claudeos/releases/staging-current` |
| Environment | `CLAUDEOS_HOME=/home/kensan/.claudeos-stg` |
| EnvironmentFiles | `/home/kensan/.config/claudeos-web-startup-stg.env`（ignore_errors=yes） |
| `/api/health` | `{"ok":true,"service":"claudeos-web-startup","dryRunOnly":false}` |
| `/api/startup/state` | 200 / 31186 bytes |
| `/` | 200 |
| listen | `127.0.0.1:3742` のみ（loopback） |
| 本番 3740 | health 不変・MainPID 3582989 不変 |
| 状態分離 | `~/.claudeos-stg/logs/web-startup-audit.log` が生成。本番 `~/.claudeos/logs/web-startup-audit.log` は 17942 bytes のまま不変 |
| Staging dashboard | `claude-startuptools-dashboard-stg.service` active / `127.0.0.1:3743` / `Environment=HOST=127.0.0.1 CLAUDEOS_HOME=~/.claudeos-stg` / ExecStart は `staging-current/scripts/dashboards/serve-dashboard.js`。本番 3737 は 200 のまま不変 |
| 状態分離の実測（dashboard） | `/api/mc-data` が 本番 `agentTeams=6` / `eventLog=15`、Staging `agentTeams=0` / `eventLog=0`（Staging は `~/.claudeos-stg` が空のため） |
| 昇格台帳 | `~/.claudeos/releases/promotions.jsonl` に `ROLLED_BACK`（health 失敗時の自動切戻し実測）と `PROMOTED` の 2 行 |

> 補足: 初回の `--no-restart` 実行は health 確認に失敗し、symlink を削除して `ROLLED_BACK` を記録した。**ロールバック経路が実環境で動作した実測例**である（意図した安全側の挙動）。

## 3. Staging の健康確認（毎回）

```bash
curl -s http://127.0.0.1:3742/api/health                     # ok:true
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3742/
systemctl --user show claudeos-web-startup-stg.service -p ActiveState,MainPID,NRestarts
tail -1 ~/.claudeos/releases/promotions.jsonl                # 直近の昇格/切戻し
bash <worktree>/scripts/e2e/staging-smoke.sh --json          # 成果物起動スモーク（11 checks）
```

`scripts/e2e/staging-smoke.sh` の実測（2026-11-23 10:23 JST・origin/main 1a96ace 以前の成果物）:

```
{"ok":true,"port":43213,"checks":11,"failed":0}
  [PASS] /api/health の service=claudeos-web-startup
  [PASS] GET / = 200 (成果物の静的 UI を配信)
  [PASS] 保護 API は認証設定どおりに応答 (code=200)
  [PASS] 不正な変更系リクエストを拒否 (code=415)
  [PASS] 監査ログが分離 CLAUDEOS_HOME 配下に作られる
  [PASS] 本番 3740 の health は起動前後で不変
```

### 3-2. 運用ツール

| ツール | 用途 | 例 |
|---|---|---|
| `bin/deploy-status.sh` | 現行成果物・previous・health・unit・直近の昇格をまとめて表示 | `bin/deploy-status.sh --json` |
| `bin/audit-log.sh` | 監査ログ（`.1`〜`.3` を時系列連結）の閲覧。`--action` / `--since` で絞る | `bin/audit-log.sh --tail 50 --action ops-restart` |
| `bin/repo-integration-status.sh` | 横断の ruleset / open PR / CLEAN+green / 台帳の健全性 | `bin/repo-integration-status.sh --classify --json` |
| `scripts/release/verify-artifact.sh` | 成果物の独立検証 | 上記 §1-2 |

### 3-3. Staging の定期検証

```bash
bin/staging-smoke-timer.sh --register        # claudeos-staging-smoke.{service,timer}（日次 05:30）
bin/staging-smoke-timer.sh --status
```

Staging 専用（本番 unit・本番ポートは unit に書かない）。`scripts/e2e/staging-smoke.sh` を空きポート・
一時 `CLAUDEOS_HOME` で実行するため、本番にも Staging の状態にも触れない。

### 3-4. 中核サービスの定期死活監視（本番・Staging 共通）

2026-11-28 の障害（下記 §7）は「unit が落ちたことを誰も見ていなかった」ことが本質だった。
`bin/core-healthcheck.sh` で 4 unit + ttyd を検査し、timer で定期実行する。

```bash
bash bin/core-healthcheck.sh --json       # 読み取り専用。22 検査 / 失敗で exit 1
bin/core-healthcheck-timer.sh --register  # claudeos-core-healthcheck.{service,timer}（5 分間隔）
bin/core-healthcheck-timer.sh --status
bin/core-healthcheck-timer.sh --unregister
```

検査内容:

| # | 検査 | 判定 |
|---|---|---|
| 1 | unit が active/running | FAIL |
| 2 | unit が enabled（再起動後に戻るか） | WARN |
| 3 | ExecStart の interpreter が実在（**203/EXEC の直接原因**） | FAIL |
| 4 | `/api/health` が 200 かつ本体が健全 | FAIL |
| 5 | 本番 console と dashboard の commit 一致 | WARN |
| 6 | 昇格台帳の最終行が読める | WARN |

### 3-5. 自動復旧と暴走抑止（有効化済み）

監視 timer は **自動復旧あり**で登録している（`--restart-if-down`）。

```bash
bin/core-healthcheck-timer.sh --register --restart-if-down
```

- 落ちている unit を timer が `systemctl --user restart` する。
- 復帰できた場合は **WARN**（落ちていた事実は残す）で、timer 自体は成功扱い。
- 復帰できない場合のみ **FAIL**（exit 1）。
- 既定（フラグ無し）は読み取り専用。自動復旧を止めたいときはフラグ無しで再登録する。

暴走抑止は unit 側の `StartLimitIntervalSec` / `StartLimitBurst` で行う（既定 300 秒 / 5 回）。
未設定だと既定の 10 秒 5 回に達するまで `RestartSec=3` で回り続け、今回の 1,207 回になった。

- 新規登録: `bin/web-startup-service.sh` / `bin/dashboard-service.sh` が unit に埋め込む
  （`CCSU_START_LIMIT_INTERVAL` / `CCSU_START_LIMIT_BURST` で上書き可）。
- 既存 unit: 次の drop-in で適用済み（再登録すれば base unit に移る）。
  `~/.config/systemd/user/<unit>.d/50-startlimit.conf`

```bash
systemctl --user show claudeos-web-startup.service -p StartLimitIntervalUSec,StartLimitBurst --value
# 5min / 5
```

`--json` の最終行は `{"ok":bool,"checks":N,"passed":N,"failed":N,"warnings":N,"results":[...]}`。
状態は `$CLAUDEOS_HOME/health/core-healthcheck.json` に残る（`--no-state` で無効化）。

## 3.5 昇格前ゲート（Production の前に必ず実行）

```bash
bin/pre-promote-check.sh --release <40hex> [--json]
```

7 項目を PASS/FAIL/WARN で判定する（**読み取り専用**）:

| # | 検査 | 扱い |
|---|---|---|
| 1 | artifact の整合（manifest / sha256 / size / tree） | FAIL |
| 2 | `staging-current` と同一 `tree_sha256` | FAIL |
| 3 | 本番 unit の `.bak-*` が存在 | FAIL（作成コマンドを表示） |
| 4 | 本番 health 200 + ok:true | FAIL |
| 5 | staging health 200 + ok:true | WARN |
| 6 | releases の空き ≥ 1 GiB | WARN |
| 7 | production-current の現状（初回は previous 不在の戻し手順を表示） | 情報 |

実測（2026-11-23 12:44）: `b0e4c4c9` に対して **7/7 PASS**（unit バックアップ `.bak-20261123-123727` を含む）。

## 4. Production を artifact 化する（人間の Y/N 後）

### 4-A. 推奨: 1 コマンドで実行する（`bin/promote-production.sh`）

```bash
# 計画を確認（何も書かない）
CCSU_PROMOTE_CONFIG_PATH=/home/kensan/Projects/Claude-StartUpTools-New-Linux/config/config.json \
  bin/promote-production.sh --release <sha> --dry-run

# 人間の Y 後に実行
CCSU_PROMOTE_CONFIG_PATH=/home/kensan/Projects/Claude-StartUpTools-New-Linux/config/config.json \
  bin/promote-production.sh --release <sha> --yes --json
```

| 手順 | 内容 | 失敗時 |
|---|---|---|
| (0) | `pre-promote-check`（7 項目） | 中止（何も変えない） |
| (0b) | 実機設定 `CCSU_PROMOTE_CONFIG_PATH` の存在・JSON 妥当性 | 中止（何も変えない） |
| (1) | 本番 unit を `.bak-<ts>` へ退避（sha256 記録） | 中止 |
| (2) | `production-current` を準備（`--no-restart`） | 中止（unit 未変更） |
| (3) | unit 定義を成果物起動へ差し替え（`--state-file <repo>/state.json` 付き。`enable --now` は稼働中 unit を再起動しないため、この時点の稼働はまだ作業ツリー） | **自動復旧** |
| (3d) | 本番 dashboard を drop-in（`…/claude-startuptools-dashboard.service.d/50-release.conf`）で成果物起動へ切替 → restart → 3737 health | **自動復旧**（drop-in を昇格前の状態へ戻す） |
| (4) | 昇格確定（**ここで restart され実体が成果物になる**。health + 台帳 PROMOTED） | **自動復旧** |
| (5) | `post-deploy-smoke --env production` | **自動復旧** |

exit: 0 成功 / 1 失敗（復旧済み）/ 2 引数 / 3 確認待ち（`--yes` 無し）/ 4 復旧も失敗（要人手 → §5）。
**注意**: worktree や成果物から実行する場合、git 管理外の実機設定は既定パスに無いため、必ず
`CCSU_PROMOTE_CONFIG_PATH` を指定する（未指定なら (0b) で安全に中止する）。
`CCSU_STATE_FILE` は既定で `CCSU_PROMOTE_CONFIG_PATH` の 2 階層上の `state.json`（= 実機 repo の state）を unit に渡す。
これにより成果物起動後もコンソールの「デプロイ準備」「保守モード」は repo 側 `state.json` を読み書きし、成果物は不変のまま保たれる
（別の場所を使う場合は `CCSU_PROMOTE_STATE_FILE` で上書き。置き場所が無ければ (0b) で中止）。
安全弁: 二重実行は lock で拒否（exit 2）、(1)〜(5) 中の INT/TERM/HUP は自動復旧する。自動復旧は、手順 (2) の前に控えた
`production-current` と `production-previous` の状態へ戻す（symlink を変える前の中断や同じ版の再昇格では版は変わらない。
昇格前に symlink が無い初回昇格では削除する）。dashboard の drop-in も昇格前の状態へ戻す。復旧中の INT/TERM/HUP は無視する。unit を戻せない場合はコンソールを、daemon-reload に失敗した場合はコンソールと dashboard を restart しない。戻せない場合も unit と dashboard の復旧は続け、`ROLLBACK_FAILED`（exit 4）にする。
手動の `release-promote.sh --rollback --no-restart` は health を確認しないため、restart と health 確認を続けて行う。

### 4-B. 手動手順（4-A が使えない場合）

**現状の課題**: 本番 unit は作業ツリー直実行で commit pin が無い。起動後にコードが進んでも実態が変わらない（2026-11-23 実測: 起動 06:46:37 に対し HEAD 09:41:47、4 commit 先行）。

実行順序（記録と実体を一致させるため、この順で行う）:

台帳 `promotions.jsonl` の `result` は `PROMOTED`・`ROLLED_BACK`・`ROLLBACK_FAILED` の 3 種類。`ROLLBACK_FAILED` は `promote-production.sh` の自動復旧も失敗した記録で、`production-current` の指す先と unit の状態を人が確認して戻す。

```bash
# 4-1. 本番 unit のバックアップ（必ず戻せる状態にする）
cp ~/.config/systemd/user/claudeos-web-startup.service \
   ~/.config/systemd/user/claudeos-web-startup.service.bak-$(date +%Y%m%d-%H%M%S)

# 4-2. production-current の symlink を用意する（restart しない。本番は今も作業ツリーで稼働中なので health は通る）
CLAUDEOS_HOME=$HOME/.claudeos bash <worktree>/bin/release-promote.sh \
  --env production --release <sha> --no-restart

# 4-3. 本番 unit を成果物起動へ差し替える（既定挙動は不変。--root / --env / --state-file だけ追加）
bash <worktree>/bin/web-startup-service.sh --register --profile production \
  --root "$HOME/.claudeos/releases/production-current" \
  --env AI_STARTUP_CONFIG_PATH=/home/kensan/Projects/Claude-StartUpTools-New-Linux/config/config.json \
  --state-file /home/kensan/Projects/Claude-StartUpTools-New-Linux/state.json

# 4-4. 同じ sha で昇格を確定する（restart + health 確認 + promotions.jsonl に PROMOTED を記録）
CLAUDEOS_HOME=$HOME/.claudeos bash <worktree>/bin/release-promote.sh \
  --env production --release <sha>

# 4-5. 配備後確認（すべて PASS してから完了とする）
curl -s http://127.0.0.1:3740/api/health
curl -s -o /dev/null -w '%{http_code}\n' https://claude-startuptools.mirai-dx-platform.com/   # 302 (Access)
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3741/terminal/                    # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3737/api/health                   # 200
systemctl --user show claudeos-web-startup.service -p ActiveState,NRestarts,ExecStart
tail -1 ~/.claudeos/releases/promotions.jsonl
journalctl --user -u claudeos-web-startup.service --since "10 min ago" | grep -ci error      # 0
```

設計上の注意:

- `release-promote --env production` は **staging-current と同一 `tree_sha256`** を要求する（未検証は `STAGING_NOT_VERIFIED` で拒否、`--force` は無い）。
- `--no-restart` でも health 確認は行われ、失敗すれば切戻す（昇格前と同じ版を指している場合は戻すものが無いため、エラーを返すだけ）。4-2 は「本番が今も作業ツリーで応答している」ため通る。
- 4-3 の `systemctl enable --now` は**既に active な unit を再起動しない**（systemd の仕様）。
  この時点で変わるのは unit ファイルだけで、稼働プロセスはまだ旧（作業ツリー）のまま。
  **実切替は 4-4 の `release-promote` が行う restart**で、4-4 が最終的な検証記録になる。
  4-3 と 4-4 の間は「unit 定義＝成果物・稼働＝作業ツリー」の過渡状態になるため、中断した場合は 4-4 をやり直すか §5 で戻す。
- **成果物起動では `--state-file` を必ず付ける**。付けないと子プロセスの `CCSU_ROOT` が
  `releases/production-current` を指し、コンソールの「デプロイ準備」「保守モード」などが
  `state.json` を**成果物の中に作ってしまう**（成果物の不変性が壊れ、リポジトリ側の state.json も更新されない）。
  `--state-file` 未指定で `--root` がリポジトリ外の場合は警告が出る（エラーにはならない）。
- 失敗時の戻しは §5。unit のバックアップがあるため、成果物側の問題と unit 側の問題を切り分けられる。

### 4-6. 配備後確認の記録（実測欄）

| 項目 | 実測値 | 判定 |
|---|---|---|
| 本番 `/api/health` | （未実施） | — |
| 公開 URL | （未実施） | — |
| terminal / dashboard | （未実施） | — |
| unit `NRestarts`（昇格後 60 秒） | （未実施） | — |
| `promotions.jsonl` 最終行 | （未実施） | — |

> 2026-11-23 時点では **Production 昇格は人間の Y/N 待ち**のため未実施。実施後にこの表を埋める。

## 5. ロールバック

**先に現在の状態を確認する。** `promote-production.sh` の自動復旧は、失敗（exit 4）した場合でも版を戻し済みのことがある。
その状態で `--rollback` を実行すると、本番がさらに 1 つ前の版へ後退する。

```bash
readlink "$HOME/.claudeos/releases/production-current"
tail -1 "$HOME/.claudeos/releases/promotions.jsonl"
```

以下の `<sha>` は昇格しようとした版。**末尾の行が今回の復旧行であること**（`commit` が `<sha>`、`at` が今回の実行時刻（UTC）、`artifact_rollback` がある）を確認してから読む。

- 今回の復旧行の `artifact_rollback` が `ROLLED_BACK` / `UNCHANGED` / `NO_PREVIOUS_REMOVED`: 成果物は戻っている。**下表の「成果物」は実行しない**。復旧行の `rollback_errors` にある項目（unit・dashboard・health）だけを直す。
- `artifact_rollback` が `FAILED`: `production-current` が `pre_promotion_target` を指すように直す。`pre_promotion_target` が空なら初回昇格なので、unit を戻した後に symlink を削除する。`production-current` が正しい場合は `production-previous` の書き戻しだけが失敗している。
- `artifact_rollback` が `KEPT`: 初回昇格で unit を戻せていない。**先に unit をバックアップから戻し**、`daemon-reload` の後に `production-current` を削除する。
- 今回の復旧行が無い（SIGKILL・再起動など）: 台帳からは推測せず、`promote-production.sh` が symlink を変える前に残した控えを読む。
  ```bash
  cat "$HOME/.claudeos/releases/production-pre-promotion.json"
  ```
  `release` が `<sha>`、`at` が今回の実行時刻であることを確認する。昇格前の版は `pre_link`（空なら初回昇格。`unit_backup` から unit を戻した後に symlink を削除する）。**控えが今回のものでない場合（手動の 4-2 / 4-4 など）は symlink を変えず**、稼働中の版を確認してから判断する。
- 自動復旧ではなく、昇格後に手動で前の版へ戻す場合: 下表の「成果物」を使う。

| 層 | 操作 |
|---|---|
| 成果物 | `CLAUDEOS_HOME=$HOME/.claudeos bash <worktree>/bin/release-promote.sh --env production --rollback` |
| unit 定義 | `cp` した `claudeos-web-startup.service.bak-<ts>` を戻し `systemctl --user daemon-reload && systemctl --user restart claudeos-web-startup.service` |
| 環境変数 | 追加した `--env` を外して unit を再登録（`--root` を外せば従来の作業ツリー起動に戻る） |
| 即時停止 | `systemctl --user stop claudeos-web-startup.service`（公開面は Tunnel 側で 502。最終手段） |

## 6. 既知の制約・未確認

- Cloudflare Access の背後（302 の先）の画面は認証情報なしでは確認できない。**人間の目視が必要**。
- Staging 用の公開 hostname / Access application は未作成（Tunnel ingress は 1 hostname のみ）。
- Staging dashboard（3743）は構築済み。Staging ttyd（3744）は意図的に未構築（端末ゲートウェイは環境非依存）。
- `scripts/e2e/staging-smoke.sh` の CI ジョブは未追加（`.github/workflows/ci.yml` の変更はセッションの self-evolution policy gate が `DEPLOY=critical` として拒否するため、人間の適用が必要）。
- `release-promote` の昇格（`--release`）は `--no-restart` でも health 確認を行う（失敗すれば切戻す。昇格前と同じ版の場合はエラーを返すだけ）。`--rollback --no-restart` は health を確認しない。初回 bootstrap ではこの挙動を理解して使うこと。

## 7. 障害記録: 2026-11-28 の本番停止（11 日間・無警告）

### 7-1. 事象

| 項目 | 実測 |
|---|---|
| 停止時刻 | 2026-11-28 19:40:10〜19:40:40 JST |
| 影響 | `claudeos-web-startup.service` (3740) と `claude-startuptools-dashboard.service` (3737) |
| 症状 | `Main process exited, code=exited, status=203/EXEC`、再起動カウンタ **1207**、3〜4 秒間隔で 1587 行 |
| 最終状態 | systemd の起動上限で停止し、その後 `disable` されたまま（`UnitFileState=disabled`） |
| 検知 | **されなかった**。監視 timer / healthcheck が存在せず、12 日後（2026-12-10）に手動点検で発見 |

### 7-2. 原因

1. `~/.nvm/versions/node/` が 19:43:10 に作り直されており、19:40 時点で unit の ExecStart が指す
   `/home/kensan/.nvm/versions/node/v22.22.3/bin/node` が**一時的に存在しなかった**。
2. その結果 203/EXEC（interpreter 不在）で起動失敗。
3. `Restart=on-failure` + `RestartSec=3` は **StartLimit 未設定**のため既定の起動上限に達するまで回り続けた。
4. 停止後 `disable` のままになり、**再起動しても戻らない**状態で放置された。

### 7-3. 復旧手順（実際に実行した手順）

```bash
# 1. 落ちている unit と原因を確認する（203/EXEC は interpreter 不在）
systemctl --user show claudeos-web-startup.service -p ActiveState,SubState,UnitFileState,ExecStart
journalctl --user -u claudeos-web-startup.service -n 40 --no-pager | grep -E "code=exited|status="

# 2. ExecStart の interpreter が実在するか確認する（無ければ nvm/OS 側の復旧が先）
ls -l /home/kensan/.nvm/versions/node/v22.22.3/bin/node

# 3. 成果物の整合を確認する（昇格済みの tree と一致しているか）
bash bin/pre-promote-check.sh --release <40hex> --json
bash scripts/release/verify-artifact.sh <40hex>

# 4. 落ちている unit を enable + start する（disable のまま放置しない）
systemctl --user enable claudeos-web-startup.service claude-startuptools-dashboard.service
systemctl --user start  claudeos-web-startup.service claude-startuptools-dashboard.service

# 5. 死活を一括確認する（22 検査）
bash bin/core-healthcheck.sh --json

# 6. 配備後スモーク（本番は 7 検査）
bash scripts/release/post-deploy-smoke.sh --env production --json
```

### 7-4. 復旧の実測（2026-12-10 12:00 JST）

| 項目 | 値 |
|---|---|
| 本番 artifact | `c3bc8ab9df63dd1c06e0556615b4e505bf1ae388`（tree `af8a8e3d…`、Staging と同一） |
| `pre-promote-check` 復旧前 | `ok:false`（production health / dashboard の 2 件 FAIL） |
| 復旧後 health | 3740 `ok:true` / 3737 `status:ok` / 3742 `ok:true` / 3743 200 / 3741 200 |
| 公開 URL | `302` → Cloudflare Access（origin 到達） |
| `post-deploy-smoke --env production` | **7 checks / 0 failed / 0 warnings** |
| `core-healthcheck` | **22 PASS / 0 WARN / 0 FAIL** |

### 7-5. 再発防止（この記録と同時に追加したもの）

- `bin/core-healthcheck.sh` + `bin/core-healthcheck-timer.sh`（§3-4）: 死活・enabled・**interpreter 実在**を 5 分間隔で検査。
- `lib/release-promote.sh`: 昇格時の restart 前に `systemctl --user enable` を行うようにした
  （disabled のまま残る経路を塞ぐ）。
- `scripts/e2e/staging-smoke.sh`: 本番が起動前から不達の場合、これまでは「不変」で PASS していた。
  前提が欠けたまま PASS にしないよう **WARN** に変更し、JSON に `warnings` を追加した。

### 7-6. 残る課題（未解決・要判断）

- ~~自動復旧は未導入~~ → **2026-12-10 に有効化**（§3-5・`--restart-if-down`）。
- ~~StartLimit 未設定~~ → **2026-12-10 に設定**（§3-5・300 秒 / 5 回。既存 unit は drop-in）。
- **ClaudeOS 自身のバックアップ不在**。`state.json` の退避手順が無い（`POSTGRESQL_BACKUP_RECOVERY.md`
  はプロジェクト DB 用）。
- **自動復旧の限界**: timer は 5 分間隔なので、落ちてから最大 5 分は停止が続く。即時性が必要なら
  `Restart=` と `StartLimit` の組み合わせで unit 側に任せる（現在は 5 回で停止する設計）。
