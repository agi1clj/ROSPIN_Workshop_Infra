#!/usr/bin/env bash
# Writes SUBMISSION.txt: team code, repository links, live URLs and the latest green run links.
# Run from anywhere after the first deployment (needs `az login` and `gh auth login`):
#   ./scripts/submission.sh
# Then open SUBMISSION.txt and fill in your team name, members and the one-sentence AI note.
set -euo pipefail
# Git Bash on Windows rewrites arguments such as /subscriptions/<id>; keep paths as they are.
export MSYS_NO_PATHCONV=1

# The Windows Azure CLI and Terraform end every output line with \r\n. Strip the \r so a value
# captured with $(...) never carries a hidden carriage return. Does nothing on Linux, macOS and WSL.
az() { command az "$@" | tr -d '\r'; }
terraform() { command terraform "$@" | tr -d '\r'; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
readonly TF_DIR="$REPO_ROOT/terraform/environments/dev"
readonly OUT="$REPO_ROOT/SUBMISSION.txt"
readonly SETTINGS="$REPO_ROOT/bootstrap/bootstrap.env"

[[ -f "$SETTINGS" ]] || { echo "ERROR: run ./bootstrap/bootstrap.sh first (bootstrap/bootstrap.env is missing)." >&2; exit 1; }
[[ ! -f "$OUT" || "${1:-}" == "--force" ]] || { echo "ERROR: SUBMISSION.txt exists. Edit it by hand, or run: $0 --force" >&2; exit 1; }

# shellcheck disable=SC1090
source <(grep -E '^(GITHUB_OWNER|INFRA_REPO|APPS_REPO|TEAM_ID)=' "$SETTINGS")

frontend_url="$(cd "$TF_DIR" && terraform output -raw frontend_url)"
backend_url="$(cd "$TF_DIR" && terraform output -raw backend_url)"

# Link to the latest successful run of a workflow (empty if none).
run_link() {
  gh run list --repo "$GITHUB_OWNER/$1" --workflow "$2" --status success --limit 1 --json url --jq '.[0].url // ""' 2>/dev/null || true
}

cat >"$OUT" <<TXT
ROSPIN Space Talks - Cloud Automation and Deployment Workshop - Submission

Team name:    <write your team name>
Team code:    $TEAM_ID
Members:
  - <name, GitHub user>
  - <name, GitHub user>

Apps repository:   https://github.com/$GITHUB_OWNER/$APPS_REPO
Infra repository:  https://github.com/$GITHUB_OWNER/$INFRA_REPO

Live frontend:     $frontend_url
Live backend:      $backend_url/docs

Green runs:
  terraform:  $(run_link "$INFRA_REPO" terraform)
  backend:    $(run_link "$APPS_REPO" backend)
  frontend:   $(run_link "$APPS_REPO" frontend)

What did your AI agent change? (one sentence)
  <write it here>
TXT
echo "Written: $OUT"
echo "Open it, fill in the <...> lines, then upload it (QR code on the last slide) or send it to your instructor."
