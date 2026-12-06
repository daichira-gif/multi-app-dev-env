# 汎用マルチアプリ開発環境 セットアップ手順

Muse のクラウド VM 上に構築した、複数アプリを並行して開発するための環境の手順書です。
Codex CLI による実装ジョブの実行、GitHub 連携（API 経由の PR 着地）、ジョブ監視ボードまでを含みます。

- 構築日： 2026-12-06
- 検証済みバージョン： codex-cli 0.174.0 / gh 2.102.0 / git 2.43.0
- 記法： `<github-user>` など山括弧は自分の値に置き換える箇所です。秘密情報（トークン等）はこの手順書にもリポジトリにも置きません。

---

## 1. 全体像

| 部品 | 役割 | 置き場所 |
|---|---|---|
| Codex CLI | 実装・調査ジョブの実行エンジン | `~/.local/bin/codex` |
| cc-dispatch.sh | ジョブ投入・状況確認・マージ承認の窓口 | `~/.dev-team/bin/cc-dispatch.sh` |
| ジョブ記録 | 依頼・状態・結果・ログ | `~/.dev-team/jobs/<YYYYMMDD-HHMMSS>/` |
| プロジェクト実体 | 各アプリの git クローン | `~/workspaces/<project>/` |
| GitHub コネクタ | PAT を Secure Vault に保持し API を叩く | `~/workspace/custom-connectors/custom.github/` |
| Dev Team Board | ジョブ状況の読み取り専用ボード | Muse の Space（`status.json` を都度読む） |

ジョブの流れ：
`依頼（質問:/実装:）→ ブランチ作成 → Codex が実装 → 検証（verify.sh）→ PR → 人がマージ承認 → squash マージ`

---

## 2. ディレクトリを用意する

```bash
mkdir -p ~/.local/bin ~/.dev-team/bin ~/.dev-team/jobs ~/workspaces
```

- `~/.dev-team/current_project` に現在のプロジェクト名が記録され、`~/.dev-team/active.lock` でジョブの多重実行を防ぎます。

## 3. Codex CLI のインストールと認証

1. 公式インストールスクリプトで導入します（導入先は `~/.codex/packages/standalone/releases/<version>-x86_64-unknown-linux-musl`）。
2. `~/.local/bin/codex` にシンボリックリンクを張ります。
3. バージョン確認：

```bash
~/.local/bin/codex --version   # codex-cli 0.174.0
```

4. 認証（デバイス認証）：

```bash
codex login --device-auth      # 表示される URL でブラウザ承認
codex login status             # "Logged in using ChatGPT" を確認
```

### 注意（ハマりどころ）
- VM イメージには別バージョンの codex（`/opt/hatch-image/bin/codex`）が同梱されており、シェルの PATH 順によってはそちらが呼ばれます。ジョブ実行系（cc-dispatch.sh）は冒頭で PATH を自前設定するため影響を受けませんが、手元の対話シェルで使う場合は `~/.local/bin` が先に来るよう PATH を通してください。

## 4. GitHub 連携（PAT + Secure Vault + API ヘルパー）

`gh auth login` を使わず、Fine-grained PAT を Muse の Secure Vault に預け、カスタムコネクタ経由で GitHub API を使う構成です。

1. GitHub で Fine-grained PAT を発行します。
   - Resource owner： 自分
   - Repository access： 対象リポジトリのみ
   - Permissions： Contents（Read and write）、Pull requests（Read and write）
2. PAT はチャットに貼らず、Secure Vault の入力カードから登録します（provider: `github`、APIキー方式、送信先ホストは `api.github.com`）。
3. カスタムコネクタを用意します（`~/workspace/custom-connectors/custom.github/`）。
   - `bin/github_api.py`： Vault の認証を付けて任意の API パスへ GET するヘルパー
   - 書き込み系（blob/tree/commit/ref/PR/マージ）は同じ認証方式で API を直接呼びます
4. 疎通確認：

```bash
python3 ~/workspace/custom-connectors/custom.github/bin/github_api.py /user
# → 自分の login が返れば OK
```

### 制約
- `gh` CLI は Vault の認証を読めないため、`gh auth status` は未ログインのままです。GitHub 操作は API 経由に統一します。
- Fine-grained PAT は「自分のリポジトリ」専用です。他人のリポジトリは、フォークして自分の側で作業し、PR は相手先に Web 画面から出す運用になります（API からの他者リポジトリへの PR 作成は 404 になります）。

## 5. cc-dispatch.sh の配置と使い方

スクリプトを `~/.dev-team/bin/cc-dispatch.sh` に置き、実行権限を付けます（このリポジトリの `scripts/cc-dispatch.sh` が実物です）。

```bash
chmod +x ~/.dev-team/bin/cc-dispatch.sh
```

コマンド一覧（末尾の `CC` は Muse への合図で、引数には含めません）：

| コマンド | 動作 |
|---|---|
| `プロジェクト追加: <名前> <git URL>` | `~/workspaces/` に clone し、対象プロジェクトに設定 |
| `プロジェクト切替: <名前>` | 対象プロジェクトを切り替え |
| `状況` | 最新ジョブの状態・検証結果・QA 監査を表示 |
| `質問: <内容>` | 読み取り専用の調査ジョブを実行 |
| `実装: <内容>` | ブランチ `muse/<job-id>` で実装→検証→PR まで実行 |
| `マージ承認 <PR番号>` | squash マージ＋ブランチ削除 |

ジョブごとの成果物（`~/.dev-team/jobs/<job-id>/`）：
`brief.md`（依頼）、`status.json`（状態）、`result.md`（結果）、`run.log`（実行ログ）、実装時は `build.md` と `qa.md` も。

## 6. PR の着地（git push が使えない場合）

VM から GitHub へは git の HTTPS 認証が無いため、`git push` は失敗します。代わりに GitHub API で同じ内容を再構成して着地させます（ローカルコミットと同一 SHA になることを確認するのが要点です）。

1. 変更ファイルごとに blob を作成（base64）
2. ベースツリー＋変更エントリで tree を作成 → ローカルの tree SHA と一致を確認
3. author/committer/メッセージ/日時をローカルコミットに合わせて commit を作成 → ローカルの commit SHA と一致を確認
4. `refs/heads/muse/<job-id>` を作成
5. PR を作成（本文はジョブの `build.md` を基にし、検証結果は実測値に直す）
6. マージは API で squash＋ブランチ削除

## 7. Dev Team Board（監視）

- `~/.dev-team/jobs/*/status.json`（最新10件）と `~/.dev-team/current_project` をサーバ側で読み、プロジェクト名・ジョブID・種別・状態・要約・PRリンク・更新時刻を一覧表示する読み取り専用のボードです。
- 書き込み・実行ボタンは持ちません。再読み込みは「更新」ボタンのみ。開くたびに実ファイルを読むため、定期実行の設定は不要です。

## 8. テスト実行環境（Playwright / e2e）

プロジェクトの e2e が Playwright の場合、ブラウザ実体は VM に無いため初回だけ導入します。

```bash
cd ~/workspaces/<project>
PLAYWRIGHT_BROWSERS_PATH=.cache/ms-playwright npx playwright install chromium
```

- プロジェクト固有の外部データ（地図タイル等）が必要な場合は、各プロジェクトの用意する取得スクリプトで揃えてから再ビルドします（例： water-patrol-demo は `python3 scripts/download-geography.py tiles`）。
- 検証の入口は各プロジェクトの `scripts/verify.sh`（依存導入→単体テスト→ビルド→e2e）に統一します。

## 9. Cloudflare Workers へのデプロイ（静的アセット）

Vite アプリはリポジトリ直下の `wrangler.jsonc` で Workers Builds からデプロイできます。

```jsonc
{
  "name": "<app-name>",
  "compatibility_date": "2026-12-06",
  "assets": { "directory": "./dist" }
}
```

- 上限チェック： `dist/` の総ファイル数 20,000 未満・各ファイル 25 MiB 未満。
- 注意： このプロジェクトの Workers Builds は main 以外のブランチのコミットでは開始直後に失敗し、main のビルドだけが成功しました。PR のブランチ側チェックの赤は失敗の判定に使わず、マージ後の main ビルドで判定します。
- `.gitignore` されている生成物（地図タイル等）はビルドに含まれません。公開物に含めたい場合は、サイズを確認したうえでリポジトリに含めます。

## 10. 運用メモ・制約まとめ

- git のグローバル user.name / user.email は未設定です。コミット時は GitHub の noreply アドレス（`<id>+<github-user>@users.noreply.github.com`）を都度 `-c` で指定しています。
- ジョブが検証失敗で止まった場合、成果物はブランチに未コミットで残ります。原因（環境要因かコードか）を切り分けてから、手動で着地させるか判断します。
- 秘密情報は Secure Vault の外に置きません。この手順書にトークン・カード情報・アカウント ID 等は含まれていません。
