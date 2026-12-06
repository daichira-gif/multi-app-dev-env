#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
export NO_PROXY="127.0.0.1,localhost"
export no_proxy="127.0.0.1,localhost"

BASE_DIR="$HOME/.dev-team"
WORK_ROOT="$HOME/workspaces"
JOBS_DIR="$BASE_DIR/jobs"
LOCK_FILE="$BASE_DIR/active.lock"
CURRENT_FILE="$BASE_DIR/current_project"

mkdir -p "$JOBS_DIR" "$WORK_ROOT"

INPUT="${*:-}"
if [ -z "$INPUT" ]; then
echo "ERROR: 指示が空です。"
exit 1
fi

# 1. プロジェクト追加
if [[ "$INPUT" =~ ^プロジェクト追加:[[:space:]]*([^[:space:]]+)[[:space:]]+([^[:space:]]+)$ ]]; then
NAME="${BASH_REMATCH[1]}"
URL="${BASH_REMATCH[2]}"
TARGET="$WORK_ROOT/$NAME"
if [ -d "$TARGET/.git" ]; then
echo "既に存在します: $NAME ($TARGET)"
else
git clone "$URL" "$TARGET"
fi
echo "$NAME" > "$CURRENT_FILE"
echo "OK: プロジェクト '$NAME' を登録し、アクティブに設定しました。"
exit 0
fi

# 2. プロジェクト切替
if [[ "$INPUT" =~ ^プロジェクト切替:[[:space:]]*([^[:space:]]+)$ ]]; then
NAME="${BASH_REMATCH[1]}"
if [ ! -d "$WORK_ROOT/$NAME/.git" ]; then
echo "ERROR: プロジェクト '$NAME' が見つかりません。登録済み一覧:"
ls -1 "$WORK_ROOT"
exit 1
fi
echo "$NAME" > "$CURRENT_FILE"
echo "OK: アクティブプロジェクトを '$NAME' に切り替えました。"
exit 0
fi

# 3. 状況確認
if [[ "$INPUT" =~ ^状況$ ]]; then
LATEST=$(ls -1t "$JOBS_DIR" 2>/dev/null | head -n 1 || true)
if [ -z "$LATEST" ]; then
echo "実行履歴はまだありません。"
exit 0
fi
echo "=== 最新ジョブ: $LATEST ==="
cat "$JOBS_DIR/$LATEST/status.json"
if [ -f "$JOBS_DIR/$LATEST/result.md" ]; then
echo ""
cat "$JOBS_DIR/$LATEST/result.md"
else
echo ""
echo "--- 実行ログ末尾 ---"
tail -n 15 "$JOBS_DIR/$LATEST/run.log" 2>/dev/null || true
fi
exit 0
fi

# アクティブプロジェクト確認
if [ ! -f "$CURRENT_FILE" ]; then
echo "ERROR: プロジェクト未設定です。先に 'プロジェクト追加: <名前> <URL> CC' を実行してください。"
exit 1
fi
PROJECT=$(cat "$CURRENT_FILE")
REPO_DIR="$WORK_ROOT/$PROJECT"

# 4. マージ承認（人間の明示承認時のみ）
if [[ "$INPUT" =~ ^マージ承認[[:space:]]*#?([0-9]+)$ ]]; then
PR_NUM="${BASH_REMATCH[1]}"
cd "$REPO_DIR"
gh pr merge "$PR_NUM" --squash --delete-branch
echo "OK: [$PROJECT] PR #$PR_NUM を main へマージしました。Cloudflare Pages の本番ビルドが自動開始されます。"
exit 0
fi

# 排他ロック（同時暴走防止）
if [ -f "$LOCK_FILE" ]; then
OLD_PID=$(cat "$LOCK_FILE" 2>/dev/null || true)
if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
echo "BUSY: 別のジョブ (PID $OLD_PID) が実行中です。'状況 CC' で確認してください。"
exit 0
fi
rm -f "$LOCK_FILE"
fi

# Codex 認証チェック
if ! codex login status >/dev/null 2>&1; then
echo "ERROR: Codex の認証が切れています。'codex login --device-auth' で再ログインしてください。"
exit 1
fi

JOB_ID="$(date +%Y%m%d-%H%M%S)"
JOB_DIR="$JOBS_DIR/$JOB_ID"
mkdir -p "$JOB_DIR"

write_status() {
local st="$1" mode="$2" summary="$3" url="${4:-}"
cat > "$JOB_DIR/status.json" <<EOF
{"job_id":"$JOB_ID","project":"$PROJECT","mode":"$mode","status":"$st","notified":false,"preview_url":"$url","summary":"$summary","updated_at":"$(date -Iseconds)"}
EOF
}

# 5. 質問モード（read-only・変更不可）
if [[ "$INPUT" =~ ^質問:[[:space:]]*(.+)$ ]]; then
BODY="${BASH_REMATCH[1]}"
cat > "$JOB_DIR/brief.md" <<EOF
あなたは読み取り専用の分析官です。ファイルは一切変更せず、以下の質問に簡潔かつ事実ベースで回答してください。
質問: $BODY
EOF
  write_status "running" "ask" "調査中" ""
  nohup bash -c ' echo $$ > "'"$LOCK_FILE"'"
trap "rm -f '"$LOCK_FILE"'" EXIT
cd "'"$REPO_DIR"'"
git fetch origin --quiet || true
if codex exec --trust -s read-only -o "'"$JOB_DIR"'/result.md" "$(cat "'"$JOB_DIR"'/brief.md")" < /dev/null; then
sed -i "s/\"status\":\"running\"/\"status\":\"done\"/" "'"$JOB_DIR"'/status.json"
else
echo "ERROR: Codex実行に失敗しました。" > "'"$JOB_DIR"'/result.md"
sed -i "s/\"status\":\"running\"/\"status\":\"failed\"/" "'"$JOB_DIR"'/status.json"
fi
' > "$JOB_DIR/run.log" 2>&1 < /dev/null &
echo "ACCEPTED: [$PROJECT] 調査ジョブ $JOB_ID を開始しました（read-only）。完了通知を待つか '状況 CC' で確認してください。"
exit 0
fi

# 6. 実装モード（workspace-write -> 検証 -> read-only監査 -> PR作成）
if [[ "$INPUT" =~ ^実装:[[:space:]]*(.+)$ ]]; then
BODY="${BASH_REMATCH[1]}"
BRANCH="muse/$JOB_ID"
cat > "$JOB_DIR/brief.md" <<EOF
あなたは実装担当です。対象リポジトリの既存規約とREADMEに従い、以下の要件を実装し、ユニットテストとビルドが通る状態にしてください。
要件: $BODY 制約: - 既存のUI表示・ロゴ・リンク・静的アセット参照を壊さないこと。 - 変更は必要最小限に留め、不要なファイルや機密情報を含めないこと。
EOF
  write_status "running" "build" "実装・検証中" ""
  nohup bash -c ' set -euo pipefail
    echo $$ > "'"$LOCK_FILE"'"
trap "rm -f '"$LOCK_FILE"'" EXIT
cd "'"$REPO_DIR"'"
git fetch origin
DEFAULT_BR=$(git symbolic-ref refs/remotes/origin/HEAD | sed "s@^refs/remotes/origin/@@")
git checkout -B "'"$BRANCH"'" "origin/$DEFAULT_BR"

# Builder
codex exec --trust -s workspace-write -o "'"$JOB_DIR"'/build.md" "$(cat "'"$JOB_DIR"'/brief.md")" < /dev/null

# 自動検証（verify.shがあれば優先、無ければnpm test / build）
VERIFY_RESULT="PASS"
if [ -x "./scripts/verify.sh" ]; then
./scripts/verify.sh || VERIFY_RESULT="FAIL"
elif [ -f "./package.json" ]; then
npm test --if-present || VERIFY_RESULT="FAIL"
npm run build --if-present || VERIFY_RESULT="FAIL"
fi

# Cloudflare Pages 上限チェック（distがある場合）
CF_CHECK="N/A"
if [ -d "./dist" ]; then
FILE_CNT=$(find ./dist -type f | wc -l) OVER_25M=$(find ./dist -type f -size +25M | wc -l)
CF_CHECK="files=${FILE_CNT}/20000, over25MiB=${OVER_25M}"
if [ "$FILE_CNT" -gt 20000 ] || [ "$OVER_25M" -gt 0 ]; then VERIFY_RESULT="FAIL"; fi
fi

# Auditor (read-only)
codex exec --trust -s read-only -o "'"$JOB_DIR"'/qa.md" "git diff をレビューし、バグ・UI崩れ・不要な変更・機密混入がないか3行で監査報告してください。" < /dev/null || true

if [ "$VERIFY_RESULT" != "PASS" ]; then
{
echo "'"$PROJECT"' ('"$BRANCH"')"
echo "検証: $VERIFY_RESULT / CF上限: $CF_CHECK"
echo "--- QA監査 ---"
cat "'"$JOB_DIR"'/qa.md" 2>/dev/null || true
} > "'"$JOB_DIR"'/result.md"
sed -i "s/\"status\":\"running\"/\"status\":\"failed\"/" "'"$JOB_DIR"'/status.json"
exit 1
fi

git add -A
git commit -m "muse: '"$JOB_ID"'"
git push -u origin "'"$BRANCH"'"
PR_URL=$(gh pr create --title "muse: '"$JOB_ID"'" --body-file "'"$JOB_DIR"'/build.md" --base "$DEFAULT_BR" --head "'"$BRANCH"'")

{
echo "1. 対象: '"$PROJECT"' / ブランチ: '"$BRANCH"' / PR: $PR_URL"
echo "2. 変更要約:"
head -n 12 "'"$JOB_DIR"'/build.md"
echo "3. 検証結果: $VERIFY_RESULT (Cloudflare上限: $CF_CHECK)"
echo " QA監査: $(head -n 3 "'"$JOB_DIR"'/qa.md" 2>/dev/null | tr "\n" " ")"
echo "4. プレビューURL: PRページの Cloudflare Pages チェックから確認してください"
echo "5. 問題なければ: マージ承認 <PR番号> CC"
} > "'"$JOB_DIR"'/result.md"
sed -i "s/\"status\":\"running\"/\"status\":\"done\"/" "'"$JOB_DIR"'/status.json"
' > "$JOB_DIR/run.log" 2>&1 < /dev/null &
echo "ACCEPTED: [$PROJECT] 実装ジョブ $JOB_ID を開始しました（ブランチ: $BRANCH）。完了通知を待つか '状況 CC' で確認してください。"
exit 0
fi

echo "ERROR: 書式が一致しません。'質問:...' / '実装:...' / '状況' / 'プロジェクト追加:...' / 'プロジェクト切替:...' / 'マージ承認 <番号>' のいずれかで送ってください。"
exit 1
