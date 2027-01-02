#!/usr/bin/env bash
# ------------------------------------------------------------------
# lib/utils.sh — Shared utilities for daily-bot modules
#
# Sourced by daily-maintenance.sh before any module runs.
# Provides: commit_and_push, config helpers, logging, summary helpers.
# ------------------------------------------------------------------

# ---- Globals (set by orchestrator before sourcing) ----
# GH_USER, GH_TOKEN, DRY_RUN, WORKDIR, SCRIPT_DIR, SUMMARY_FILE

# Isolated mode for every Python call: never import modules (yaml.py, json.py...)
# from the repository being processed.
python3() { command python3 -I "$@"; }

# The bot runs in separate phases, set by daily-maintenance.sh:
#   analyze  runs third-party code, has no GitHub token
#   publish  has the write token, runs no third-party code
in_phase() { [[ "${DAILYBOT_PHASE:-}" == "$1" ]]; }

# Path of a Node tool: the repo's own copy if installed, else the bot's pinned one.
_node_tool() {
  if [[ -x "node_modules/.bin/$1" ]]; then
    echo "./node_modules/.bin/$1"
  else
    command -v "$1"
  fi
}

# ---- Summary / Logging ----

# Counters
TOTAL_REPOS=0
TOTAL_FIXES=0
TOTAL_ERRORS=0

init_summary() {
  SUMMARY_FILE="${SUMMARY_FILE:-${WORKDIR}/summary.json}"
  echo '[]' > "$SUMMARY_FILE"
}

# Append a structured entry to the summary JSON.
# Usage: log_summary "repo-name" "module" "action" "detail"
#
# SECURITY: these values can contain text written by strangers (issue titles,
# link-checker output, file names). They are passed to Python/jq as arguments
# and must never be pasted into program source. `python3 -I` also stops Python
# from importing modules (e.g. a json.py) out of the repository being scanned.
log_summary() {
  local repo="$1" module="$2" action="$3" detail="$4"
  local ts
  ts=$(date -u +'%Y-%m-%dT%H:%M:%SZ')

  if command -v python3 &>/dev/null && command python3 -I -c "import sys" &>/dev/null; then
    command python3 -I -c '
import json, sys

path = sys.argv[1]
entry = dict(zip(("ts", "repo", "module", "action", "detail"), sys.argv[2:7]))
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    data.append(entry)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
except Exception as exc:
    # Keep the entry: every reader of summary.json also reads the .ndjson file.
    with open(path + ".ndjson", "a", encoding="utf-8") as f:
        f.write(json.dumps(entry) + "\n")
    print(f"   [WARN]  summary.json not updated ({type(exc).__name__}); entry kept in .ndjson", file=sys.stderr)
' "$SUMMARY_FILE" "$ts" "$repo" "$module" "$action" "$detail" \
      || log_error "Could not record summary entry for ${repo} (${module}/${action})" >&2
  elif command -v jq &>/dev/null; then
    jq -cn --arg ts "$ts" --arg repo "$repo" --arg module "$module" --arg action "$action" --arg detail "$detail" \
      '{ts: $ts, repo: $repo, module: $module, action: $action, detail: $detail}' >> "${SUMMARY_FILE}.ndjson" \
      || log_error "Could not record summary entry for ${repo} (${module}/${action})" >&2
  else
    log_error "python3 or jq is required to record summary entry for ${repo} (${module}/${action})" >&2
  fi
  return 0
}

log_info()  { echo "   [INFO]  $*"; }
log_warn()  { echo "   [WARN]  $*"; }
# An error means the bot itself could not do its job, and fails the whole run.
# It is also written to a file, because counters are lost in subshells.
# Problems found IN a repository (failing tests, missing license) are warnings.
log_error() {
  echo "   [ERROR] $*"
  TOTAL_ERRORS=$((TOTAL_ERRORS + 1))
  if [[ -n "${FAILURES_FILE:-}" ]]; then
    echo "$*" >> "$FAILURES_FILE"
  fi
}

# ---- Git helpers ----

# Stage exactly the named files and nothing else.
# Anything staged earlier is unstaged first, so it cannot ride along in the
# next commit. Paths are literal: a file called "[slug].tsx" is not a pattern.
# Returns 1 if nothing was staged, 2 on failure.
stage_only() {
  if (( $# == 0 )); then
    log_error "Refusing to stage files: no explicit file list was given"
    return 2
  fi
  if ! git reset -q; then
    log_error "Could not clear the staging area in $(basename "$PWD")"
    return 2
  fi

  local path
  for path in "$@"; do
    if ! git --literal-pathspecs ls-files --error-unmatch -- "$path" &>/dev/null; then
      # Not tracked: skip if it does not exist, or if the repo ignores it.
      [[ -e "$path" ]] || continue
      if git check-ignore -q -- "$path"; then
        log_warn "Not committing ${path}: it is ignored by this repository"
        continue
      fi
    fi
    if ! git --literal-pathspecs add -A -- "$path"; then
      log_error "Could not stage ${path}"
      return 2
    fi
  done

  if git diff --cached --quiet; then
    return 1
  fi
  return 0
}

# Unstage everything and restore the named files to the last commit, so a change
# that was not accepted cannot leak into a later commit.
# Untracked files are left alone; they are never staged unless named explicitly.
discard_changes() {
  if ! git reset -q; then
    log_error "Could not clear the staging area in $(basename "$PWD")"
    return 1
  fi
  local path
  for path in "$@"; do
    if git --literal-pathspecs ls-files --error-unmatch -- "$path" &>/dev/null; then
      if ! git --literal-pathspecs checkout -q HEAD -- "$path"; then
        log_error "Could not restore ${path}"
        return 1
      fi
    fi
  done
  return 0
}

# Commit the named files to the current branch and push.
# Usage: commit_and_push "message" file [file...]
# Returns 1 if there was nothing to commit, 2 on failure.
commit_and_push() {
  local msg="$1"
  shift
  stage_only "$@" || return $?

  # Identity is set via git config --global in the workflow.
  # Using GIT_AUTHOR_* and GIT_COMMITTER_* ensures both match the GitHub account.
  GIT_AUTHOR_NAME="Param96" \
  GIT_AUTHOR_EMAIL="paramppatel100@gmail.com" \
  GIT_COMMITTER_NAME="Param96" \
  GIT_COMMITTER_EMAIL="paramppatel100@gmail.com" \
  git commit -m "$msg" -q || {
    log_error "Failed to create maintenance commit: $msg"
    log_summary "$(basename "$PWD")" "git" "error" "Failed to create maintenance commit"
    return 2
  }
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [dry-run] would push: $msg"
  else
    if ! git push -q; then
      log_error "Failed to push maintenance commit: $msg"
      log_summary "$(basename "$PWD")" "git" "error" "Failed to push maintenance commit"
      return 2
    fi
  fi
  TOTAL_FIXES=$((TOTAL_FIXES + 1))
  return 0
}

# Used for formatting-only changes (ESLint, Prettier, Black).
# Always commits directly to the default branch (same as commit_and_push).
commit_and_push_safe() {
  commit_and_push "$@"
}

# Generate a diff preview of staged changes for PR body or logging.
diff_preview() {
  local max_lines="${1:-200}"
  local diff_output
  diff_output=$(git diff --cached --stat 2>/dev/null || true)
  local detailed
  detailed=$(git diff --cached 2>/dev/null | head -n "$max_lines" || true)
  if [[ -n "$detailed" ]]; then
    printf '%s\n\n```diff\n%s\n```' "$diff_output" "$detailed"
  else
    echo "$diff_output"
  fi
}

# Record a pull-request failure both in the log and in the report.
_pr_failed() {
  log_error "$2"
  log_summary "$1" "pull-request" "error" "$2"
}

# Propose risky fixes as a pull request instead of committing directly.
# Usage: propose_as_pr "repo_name" "branch-suffix" "PR Title" "PR body text" file [file...]
# Returns 0 if proposed (or already open), 1 if there was nothing to propose, 2 on failure.
# Whatever happens, the named files must not stay modified on the starting
# branch: the change may only reach that branch through the pull request.
propose_as_pr() {
  local repo_name="$1"
  local branch_suffix="$2"
  local pr_title="$3"
  local pr_body="$4"
  shift 4
  local today
  today=$(date -u +'%Y-%m-%d')
  local branch_name="daily-bot/${branch_suffix}-${today}"

  local stage_rc=0
  stage_only "$@" || stage_rc=$?
  if (( stage_rc == 1 )); then
    log_info "No changes to propose for ${repo_name}"
    return 1
  elif (( stage_rc != 0 )); then
    discard_changes "$@" || true
    _pr_failed "$repo_name" "Could not prepare PR '${pr_title}' for ${repo_name}"
    return 2
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    local preview
    preview=$(diff_preview 100)
    echo "  [dry-run] would open PR '${pr_title}' on branch '${branch_name}'"
    echo "  [dry-run] diff preview:"
    echo "$preview"
    discard_changes "$@" || return 2
    return 0
  fi

  # Detect default branch
  local default_branch
  default_branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@' || echo "main")

  default_branch="${default_branch:-main}"

  # Check if a PR of this kind is already open, from today or any earlier day
  local existing_pr
  if ! existing_pr=$(gh pr list --state open --limit 500 --json number,headRefName \
    --jq "[.[] | select(.headRefName | startswith(\"daily-bot/${branch_suffix}-\"))][0].number"); then
    discard_changes "$@" || true
    _pr_failed "$repo_name" "Could not check existing PRs for ${repo_name}; no PR opened"
    return 2
  fi
  if [[ -n "$existing_pr" && "$existing_pr" != "null" ]]; then
    log_info "PR #${existing_pr} already exists for ${branch_suffix} on ${repo_name}; skipping"
    discard_changes "$@" || return 2
    return 0
  fi

  # Create branch, commit, push, open PR
  git checkout -b "$branch_name" -q 2>/dev/null || {
    # Branch might exist remotely; try a fresh one with a counter
    branch_name="${branch_name}-$(date +%s)"
    git checkout -b "$branch_name" -q || {
      discard_changes "$@" || true
      _pr_failed "$repo_name" "Failed to create branch ${branch_name} for ${repo_name}"
      return 2
    }
  }

  local failure=""

  GIT_AUTHOR_NAME="Param96" \
  GIT_AUTHOR_EMAIL="paramppatel100@gmail.com" \
  GIT_COMMITTER_NAME="Param96" \
  GIT_COMMITTER_EMAIL="paramppatel100@gmail.com" \
  git commit -m "$pr_title" -q || {
    failure="Failed to commit changes for PR '${pr_title}' on ${repo_name}"
    discard_changes "$@" || true
  }

  if [[ -z "$failure" ]]; then
    if ! git push -u origin "$branch_name" -q; then
      failure="Failed to push branch ${branch_name} for ${repo_name}"
    elif ! gh pr create \
      --base "$default_branch" \
      --head "$branch_name" \
      --title "$pr_title" \
      --body "$pr_body"; then
      failure="Failed to create PR for ${repo_name} (branch: ${branch_name})"
    fi
  fi

  # Switch back to default branch
  if ! git checkout "$default_branch" -q; then
    failure="${failure:+${failure}; }Could not return to ${default_branch} on ${repo_name}"
  fi

  if [[ -n "$failure" ]]; then
    _pr_failed "$repo_name" "$failure"
    return 2
  fi

  TOTAL_FIXES=$((TOTAL_FIXES + 1))
  log_info "Opened PR '${pr_title}' on ${repo_name} (branch: ${branch_name})"
  return 0
}

# Check CI status for a specific commit SHA.
# Returns: "success", "failure", "pending", or "none" (no CI configured)
check_ci_status() {
  local repo_name="$1"
  local commit_sha="$2"
  local gh_user="${GH_USER:-}"

  if [[ -z "$gh_user" || -z "$commit_sha" ]]; then
    echo "none"
    return 0
  fi

  api_throttle

  local status_json
  status_json=$(gh api "repos/${gh_user}/${repo_name}/commits/${commit_sha}/check-runs" \
    --jq '{total: .total_count, conclusion: [.check_runs[].conclusion], status: [.check_runs[].status]}' \
    2>/dev/null || echo '{"total":0}')

  local total
  total=$(echo "$status_json" | python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
print(d.get('total', 0))
" 2>/dev/null || echo "0")

  if [[ "$total" == "0" ]]; then
    echo "none"
    return 0
  fi

  # Check if any are still running
  local has_pending
  has_pending=$(echo "$status_json" | python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
statuses = d.get('status', [])
print('true' if any(s in ('queued','in_progress') for s in statuses) else 'false')
" 2>/dev/null || echo "false")

  if [[ "$has_pending" == "true" ]]; then
    echo "pending"
    return 0
  fi

  # Check conclusions
  local has_failure
  has_failure=$(echo "$status_json" | python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
conclusions = d.get('conclusion', [])
print('true' if any(c in ('failure','timed_out','cancelled') for c in conclusions) else 'false')
" 2>/dev/null || echo "false")

  if [[ "$has_failure" == "true" ]]; then
    echo "failure"
  else
    echo "success"
  fi
}

# DISABLED: automatic rollback is switched off in code, whatever the config says.
#
# Do not restore the old `git revert` call. The bot works in one-commit shallow
# clones, where git sees no parent commit, so reverting deletes EVERY file in the
# repository. A safe version needs at least: enough history to have a parent, a
# refusal to revert parentless commits, a bot identity distinct from the owner's,
# and a check of the resulting diff before pushing.
rollback_commit() {
  local repo_name="$1"
  local commit_sha="$3"
  log_error "Automatic rollback is disabled; commit ${commit_sha:0:8} on ${repo_name} was NOT reverted"
  return 1
}

# ---- Rate Limit Awareness ----

# Check GitHub API rate limit and sleep if below threshold.
api_throttle() {
  local threshold="${1:-250}"

  local rate_json
  rate_json=$(gh api rate_limit --jq '.resources.core' 2>/dev/null || echo '{}')

  if [[ -z "$rate_json" || "$rate_json" == "{}" ]]; then
    return 0
  fi

  local remaining reset_ts
  remaining=$(echo "$rate_json" | python3 -c "
import sys, json
d = json.loads(sys.stdin.read())
print(d.get('remaining', 5000))
" 2>/dev/null || echo "5000")

  if (( remaining < threshold )); then
    reset_ts=$(echo "$rate_json" | python3 -c "
import sys, json, time
d = json.loads(sys.stdin.read())
reset = d.get('reset', 0)
wait = max(0, int(reset - time.time()) + 5)
print(wait)
" 2>/dev/null || echo "60")

    log_warn "API rate limit low (${remaining} remaining). Sleeping ${reset_ts}s until reset..."
    sleep "$reset_ts"
  fi
}

# Wrapper around gh api that checks rate limits before each call.
gh_api_safe() {
  api_throttle
  gh api "$@"
}

# ---- Per-repo config ----

# Self-healing config flag — set to true if repo config is malformed
_REPO_CFG_MALFORMED=""

# Reads a key from the repo's .daily-bot.yml (or falls back to default).
# Self-healing: if repo config is malformed YAML, falls back to defaults
# and logs the parse error clearly. Never aborts.
# Usage: cfg_get "lint.eslint" => "true"
cfg_get() {
  local key="$1"
  local fallback="${2-true}"
  local repo_cfg=".daily-bot.yml"
  local default_cfg="${SCRIPT_DIR}/daily-bot.default.yml"
  local val=""

  if [[ -f "$repo_cfg" && -z "$_REPO_CFG_MALFORMED" ]]; then
    val=$(_yaml_read_safe "$repo_cfg" "$key")
    if [[ "$val" == "__YAML_PARSE_ERROR__" ]]; then
      # Self-healing: mark config as malformed, fall back to defaults
      _REPO_CFG_MALFORMED="true"
      local repo_name
      repo_name=$(basename "$(pwd)")
      log_warn "Malformed .daily-bot.yml in ${repo_name} — falling back to bot-wide defaults"
      log_summary "${repo_name}" "config" "parse_error" "WARNING: Malformed .daily-bot.yml — using defaults"
      val=""
    fi
  fi
  if [[ -z "$val" && -f "$default_cfg" ]]; then
    val=$(_yaml_read "$default_cfg" "$key")
  fi
  # Ultimate fallback
  echo "${val:-$fallback}"
}

# Reset per-repo config state (called at start of each repo processing)
reset_repo_config() {
  _REPO_CFG_MALFORMED=""
}

# Internal: read a dot-path key from a YAML file.
_yaml_read() {
  local file="$1" key="$2"
  # Prefer yq if available
  if command -v yq &>/dev/null; then
    yq -r ".$key | select(tag != \"!!null\")" "$file" 2>/dev/null
    return
  fi
  # Fallback: python3 + PyYAML
  if command -v python3 &>/dev/null; then
    python3 -c "
import yaml, sys, functools
with open('$file') as f:
    d = yaml.safe_load(f) or {}
keys = '$key'.split('.')
val = functools.reduce(lambda c, k: (c or {}).get(k), keys, d)
if val is not None:
    print(str(val).lower() if isinstance(val, bool) else val)
" 2>/dev/null
    return
  fi
  # Last resort: grep for simple flat keys (won't work for nested)
  grep -E "^\s*${key##*.}:" "$file" 2>/dev/null | head -1 | awk '{print $2}'
}

# Self-healing wrapper: returns __YAML_PARSE_ERROR__ on malformed YAML
_yaml_read_safe() {
  local file="$1" key="$2"
  local result
  # First, validate the YAML file is parseable. Same order as _yaml_read: the
  # publish job has yq but no PyYAML.
  if command -v yq &>/dev/null; then
    if ! yq '.' "$file" >/dev/null 2>&1; then
      echo "__YAML_PARSE_ERROR__"
      return
    fi
  elif command -v python3 &>/dev/null; then
    if ! python3 -c "import yaml; yaml.safe_load(open('$file'))" 2>/dev/null; then
      echo "__YAML_PARSE_ERROR__"
      return
    fi
  fi
  _yaml_read "$file" "$key"
}

# Check if a module is enabled in per-repo config.
# Usage: module_enabled "security" || return 0
module_enabled() {
  local module="$1"
  local val
  val=$(cfg_get "${module}.enabled")
  [[ "$val" == "true" ]]
}

# ---- Pagination helper ----

# Fetch all repos for a user, handling GitHub API pagination.
fetch_all_repos() {
  local user="$1"
  local page=1
  local per_page=100
  local all_repos=""

  while true; do
    api_throttle >&2  # stdout is the list of names
    local batch
    # First line: how many repos GitHub sent, before filtering. Private repos are
    # left out: their code and findings would end up in this project's logs.
    batch=$(gh api "users/${user}/repos?per_page=${per_page}&page=${page}&type=owner" \
      --jq 'length, (.[] | select(.fork==false and .archived==false and .private==false) | .name)') || return 1
    local count names
    count=$(head -n 1 <<< "$batch")
    names=$(tail -n +2 <<< "$batch")
    [[ "$count" =~ ^[0-9]+$ ]] || return 1
    if [[ -n "$names" ]]; then
      all_repos="${all_repos}${all_repos:+$'\n'}${names}"
    fi
    # If we got fewer than per_page, we've reached the end
    if (( count < per_page )); then
      break
    fi
    page=$((page + 1))
  done

  echo "$all_repos"
}

# Fetch repo metadata as JSON (stars, forks, open_issues, description, topics).
fetch_repo_meta() {
  local user="$1" repo="$2"
  api_throttle
  gh api "repos/${user}/${repo}" --jq '{
    stars: .stargazers_count,
    forks: .forks_count,
    open_issues: .open_issues_count,
    language: (.language // "Unknown"),
    description: (.description // ""),
    topics: (.topics // []),
    has_license: (.license != null),
    default_branch: .default_branch
  }' 2>/dev/null
}

# ---- Webhook notification (tiered) ----

# Send a webhook message. Used for routine notifications (batched in daily digest).
send_webhook() {
  local message="$1"
  # The webhook address is a secret the analyze phase does not have:
  # queue the message and let the publish phase send it.
  if in_phase analyze; then
    python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$message" >> "${STAGING_DIR}/alerts.ndjson" \
      || log_error "Could not queue an alert"
    return 0
  fi
  local webhook_url="${WEBHOOK_URL:-}"
  if [[ -z "$webhook_url" ]]; then
    return 0
  fi
  # Works for both Discord and Slack webhooks
  curl -sfS -H "Content-Type: application/json" \
    -d "{\"content\": $(printf '%s' "$message" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))'), \"text\": $(printf '%s' "$message" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))')}" \
    "$webhook_url" || log_error "Webhook notification failed"
}

# Send a CRITICAL webhook alert immediately.
# Used for: exposed secrets, broken CI, failed auto-fix revert, stale secrets.
send_webhook_critical() {
  local message="$1"
  # Prefix with alarm emoji for critical alerts
  send_webhook "🚨 CRITICAL: ${message}"
}

# Queue a routine notification for the daily digest (append to file).
# These are NOT sent immediately — they are batched into the daily summary.
queue_routine_notification() {
  local message="$1"
  local digest_file="${WORKDIR:-/tmp}/routine-notifications.txt"
  echo "$(date -u +'%H:%M UTC') — ${message}" >> "$digest_file"
}
