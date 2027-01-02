#!/usr/bin/env bash
set -euo pipefail

# ------------------------------------------------------------------
# Daily Repo Maintenance — Main Orchestrator
#
# Three phases, run as separate GitHub Actions jobs on separate machines so
# that third-party code and the GitHub write token never meet:
#
#   plan                     List the repos to maintain, as JSON.
#                            Needs GH_TOKEN (read-only is enough).
#   analyze REPO RESULTS_DIR Run linters, scanners, builds and tests on one repo.
#                            Runs third-party code. Refuses to start with a token.
#                            Writes RESULTS_DIR/result-REPO/REPO.json only.
#   publish RESULTS_DIR      Check the results, then open PRs, push, and report.
#                            Needs GH_TOKEN (write). Runs no third-party code.
#                            Needs REPOS_JSON, the output of plan.
#
# Any [ERROR] makes the phase, and so the GitHub Actions job, fail.
#
# Settings: GH_USER (required), DRY_RUN, WEBHOOK_URL (publish only),
#           EXCLUDE_FILE (one repo name per line)
# ------------------------------------------------------------------

export GH_USER="${GH_USER:?GH_USER not set}"
export DRY_RUN="${DRY_RUN:-false}"
export SCRIPT_DIR
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export EXCLUDE_FILE="${EXCLUDE_FILE:-${SCRIPT_DIR}/exclude.txt}"

usage() {
  sed -n '4,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

load_bot() {
  # shellcheck source=lib/utils.sh
  source "${SCRIPT_DIR}/lib/utils.sh"
  # shellcheck source=lib/changes.sh
  source "${SCRIPT_DIR}/lib/changes.sh"
  local mod
  for mod in "${SCRIPT_DIR}"/modules/*.sh; do
    # shellcheck source=/dev/null
    source "$mod"
  done
}

is_excluded() {
  local repo="$1"
  [[ -f "$EXCLUDE_FILE" ]] && grep -qxF "$repo" "$EXCLUDE_FILE"
}

valid_repo_name() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != "." && "$1" != ".." ]]
}

# ---- Phase 1: plan ----

phase_plan() {
  load_bot
  local repos repo names=()
  if ! repos=$(fetch_all_repos "$GH_USER"); then
    log_error "Could not list the repositories of ${GH_USER}" >&2
    return 1
  fi
  for repo in $repos; do
    if ! valid_repo_name "$repo"; then
      log_error "Unexpected repository name from GitHub" >&2
      return 1
    elif is_excluded "$repo"; then
      echo "-- Skipping excluded repo: $repo" >&2
    else
      names+=("$repo")
    fi
  done
  if (( ${#names[@]} == 0 )); then
    log_error "No repositories to maintain" >&2
    return 1
  fi
  echo "-- ${#names[@]} repo(s) to maintain" >&2
  python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${names[@]}"
}

# ---- Phase 2: analyze ----

# Start again with an almost empty environment, so that third-party code sees
# only what is listed here.
start_clean_analyze() {
  local name
  for name in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN PAT_TOKEN WEBHOOK_URL; do
    if [[ -n "${!name:-}" ]]; then
      echo "[ERROR] ${name} is set. The analyze phase runs third-party code and must not have secrets." >&2
      exit 1
    fi
  done
  if [[ "${GITHUB_ACTIONS:-}" != "true" && "${ALLOW_LOCAL_ANALYSIS:-}" != "true" ]]; then
    echo "[ERROR] analyze runs the code and packages of each repo. On your own computer that code could read your saved logins." >&2
    echo "        Run it in GitHub Actions, or set ALLOW_LOCAL_ANALYSIS=true in a disposable environment." >&2
    exit 1
  fi

  local work keep=()
  work=$(mktemp -d)
  mkdir "$work/home" "$work/tmp"
  for name in LANG LC_ALL LD_LIBRARY_PATH GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM GIT_ALLOW_PROTOCOL; do
    if [[ -n "${!name:-}" ]]; then keep+=("${name}=${!name}"); fi
  done
  local rc=0
  env -i PATH="$PATH" HOME="$work/home" TMPDIR="$work/tmp" CI=true GIT_TERMINAL_PROMPT=0 \
    GH_USER="$GH_USER" EXCLUDE_FILE="$EXCLUDE_FILE" WORKDIR="$work" DAILYBOT_PHASE=analyze \
    ${keep[@]+"${keep[@]}"} \
    bash "${SCRIPT_DIR}/daily-maintenance.sh" analyze "$1" "$2" || rc=$?
  # Package caches can be read-only
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
  return "$rc"
}

phase_analyze() {
  local repo="$1" results="$2"
  load_bot

  if ! valid_repo_name "$repo"; then
    log_error "Invalid repository name"
    return 1
  fi
  if is_excluded "$repo"; then
    echo "-- Skipping excluded repo: $repo"
    return 0
  fi

  echo "== Analyzing: $repo"
  export STAGING_DIR="${WORKDIR}/staging"
  export SUMMARY_FILE="${STAGING_DIR}/summary.json" FAILURES_FILE="${STAGING_DIR}/failures.txt"
  results="${results}/result-${repo}"
  mkdir -p "$STAGING_DIR" "$results"
  results=$(cd "$results" && pwd)
  echo '[]' > "$SUMMARY_FILE"
  : > "$FAILURES_FILE"

  local repo_dir="${WORKDIR}/${repo}" base
  if ! git clone --depth 1 "https://github.com/${GH_USER}/${repo}.git" "$repo_dir" -q; then
    log_error "Clone failed for $repo"
    return 1
  fi
  cd "$repo_dir"
  if ! base=$(git rev-parse --verify -q HEAD); then
    log_error "$repo has no commits; add it to exclude.txt"
    return 1
  fi
  reset_repo_config

  # 1. Tools: each saves its changes and leaves the tree as it found it
  run_lint_format "$repo" "$repo_dir" || true
  run_security "$repo" "$repo_dir" || true
  run_code_quality "$repo" "$repo_dir" || true
  run_dependency_update "$repo" "$repo_dir" || true
  run_repo_hygiene "$repo" "$repo_dir" || true
  run_docs "$repo" "$repo_dir" || true

  # 2. Build and test the original code, then every change on its own
  validate_changes "$repo" "$repo_dir"

  # 3. One file per repo, written in one step: workers never share a file
  cd "$WORKDIR"
  if ! python3 "${SCRIPT_DIR}/lib/result.py" pack "$STAGING_DIR" "${results}/${repo}.json" "$repo" "$base"; then
    log_error "Could not write the result for $repo"
  fi
  [[ ! -s "$FAILURES_FILE" ]]
}

# ---- Phase 3: publish ----

publish_repo() {
  local repo="$1" results="$2"
  echo "============================================="
  echo "-- Publishing: $repo"
  echo "============================================="
  TOTAL_REPOS=$((TOTAL_REPOS + 1))

  # One folder per repo, so one repo's artifact cannot replace another's file
  local source="${results}/result-${repo}/${repo}.json"
  local result="${WORKDIR}/unpacked/${repo}" repo_dir="${WORKDIR}/repos/${repo}"
  if [[ ! -f "$source" ]]; then
    log_error "No analysis result for ${repo}"
    return 0
  fi
  if ! python3 "${SCRIPT_DIR}/lib/result.py" unpack "$source" "$result" "$repo"; then
    log_error "Rejected the analysis result for ${repo}"
    return 0
  fi
  if [[ -s "${result}/errors.txt" ]]; then
    log_error "Analysis of ${repo} had errors: $(head -n 3 "${result}/errors.txt" | tr '\n' ';')"
  fi

  # Each repo has its own summary file; they are merged at the end
  SUMMARY_FILE="${WORKDIR}/summaries/${repo}.json"
  cp "${result}/summary.json" "$SUMMARY_FILE"

  local alert
  while IFS= read -r alert; do
    send_webhook "$alert"
  done < "${result}/alerts.txt"

  api_throttle
  if ! git clone --depth 1 "https://github.com/${GH_USER}/${repo}.git" "$repo_dir" -q; then
    log_error "Clone failed for $repo"
    log_summary "$repo" "clone" "error" "clone failed"
    return 0
  fi
  cd "$repo_dir" || return 0
  reset_repo_config

  run_rollback "$repo" "$repo_dir" || true
  publish_changes "$repo" "$result" || true
  run_dependency_update "$repo" "$repo_dir" || true
  run_repo_hygiene "$repo" "$repo_dir" || true
  run_docs_publish "$repo" "$result" || true
  run_backup "$repo" "$repo_dir" || true
  run_issue_generator "$repo" "$repo_dir" || true
  run_reporting_per_repo "$repo" "$repo_dir" || true

  # ---- Log entry ----
  local log_file="daily-log.md"
  [[ -f "$log_file" ]] || echo "# Daily Maintenance Log" > "$log_file"
  echo "- $(date -u +'%Y-%m-%d %H:%M UTC'): maintenance check completed." >> "$log_file"
  commit_and_push "chore: daily maintenance check" "$log_file" || true

  cd "$WORKDIR" || return 0
  echo ""
}

publish_reports() {
  SUMMARY_FILE="${WORKDIR}/summary.json"
  if ! python3 "${SCRIPT_DIR}/lib/result.py" merge "${WORKDIR}/summaries" "$SUMMARY_FILE"; then
    log_error "Could not combine the per-repo summaries"
    echo '[]' > "$SUMMARY_FILE"
  fi

  # Reports go into a fresh clone: this bot's own repo may have moved on since
  # the job started, and GitHub would reject a push from an outdated copy.
  local bot_repo="${GITHUB_REPOSITORY:-${GH_USER}/daily-bot}"
  export REPORT_DIR="${WORKDIR}/report-repo"
  if ! git clone --depth 1 "https://github.com/${bot_repo}.git" "$REPORT_DIR" -q; then
    log_error "Could not clone ${bot_repo}; reports not published"
    return 0
  fi
  cd "$REPORT_DIR" || return 0

  local sbom repo sboms=()
  for sbom in "${WORKDIR}"/unpacked/*/sbom.json; do
    [[ -f "$sbom" ]] || continue
    repo=$(basename "$(dirname "$sbom")")
    mkdir -p reports/sbom
    cp "$sbom" "reports/sbom/${repo}-sbom.json"
    sboms+=("reports/sbom/${repo}-sbom.json")
  done
  if (( ${#sboms[@]} > 0 )); then
    commit_and_push "docs: update SBOMs" "${sboms[@]}" || true
  fi

  run_reporting_final || true
  cd "$WORKDIR" || return 0
}

phase_publish() {
  local results="$1"
  export GH_TOKEN="${GH_TOKEN:?GH_TOKEN not set}"
  export DAILYBOT_PHASE=publish
  load_bot

  # git asks this helper for the token when it needs it, so the token is never
  # part of a URL or saved in .git/config. Hooks stay off as a precaution.
  export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=3
  export GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=""
  export GIT_CONFIG_KEY_1=credential.https://github.com.helper
  # shellcheck disable=SC2016  # expanded by git, not here
  export GIT_CONFIG_VALUE_1='!f() { echo username=x-access-token; echo "password=${GH_TOKEN}"; }; f'
  export GIT_CONFIG_KEY_2=core.hooksPath GIT_CONFIG_VALUE_2=/dev/null

  export WORKDIR
  WORKDIR=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf '$WORKDIR'" EXIT
  export FAILURES_FILE="${WORKDIR}/failures.txt" SUMMARY_FILE="${WORKDIR}/summary.json"
  mkdir "${WORKDIR}/unpacked" "${WORKDIR}/repos" "${WORKDIR}/summaries"
  : > "$FAILURES_FILE"

  echo "== Daily maintenance for ${GH_USER}, $(date -u +'%Y-%m-%d %H:%M UTC'), dry run: ${DRY_RUN}"

  local repos repo
  if ! repos=$(python3 -c 'import json,sys; print("\n".join(json.loads(sys.argv[1])))' "${REPOS_JSON:-}" 2>/dev/null) || [[ -z "$repos" ]]; then
    log_error "No repository list from the plan phase"
    repos=""
  fi
  if ! results=$(cd "$results" 2>/dev/null && pwd); then
    log_error "No analysis results were downloaded"
    results="${WORKDIR}/none"
  fi

  cd "$WORKDIR"
  for repo in $repos; do
    if valid_repo_name "$repo"; then
      publish_repo "$repo" "$results"
    else
      log_error "Invalid repository name in the plan"
    fi
  done
  publish_reports

  echo "== Done! Repos: ${TOTAL_REPOS} | Fixes: ${TOTAL_FIXES} | Errors: $(wc -l < "$FAILURES_FILE" | tr -d ' ')"
  if [[ -s "$FAILURES_FILE" ]]; then
    echo "== FAILED. These steps did not work:"
    sed 's/^/   - /' "$FAILURES_FILE"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      { echo "### Maintenance run failed"; echo '```'; cat "$FAILURES_FILE"; echo '```'; } >> "$GITHUB_STEP_SUMMARY"
    fi
    return 1
  fi
}

# ---- Main ----

case "${1:-}" in
  plan)
    [[ $# -eq 1 ]] || usage
    phase_plan ;;
  analyze)
    [[ $# -eq 3 ]] || usage
    if [[ "${DAILYBOT_PHASE:-}" == "analyze" ]]; then
      phase_analyze "$2" "$3"
    else
      start_clean_analyze "$2" "$3"
    fi ;;
  publish)
    [[ $# -eq 2 ]] || usage
    phase_publish "$2" ;;
  *) usage ;;
esac
