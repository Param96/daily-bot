#!/usr/bin/env bash
# ------------------------------------------------------------------
# tests/safety-regressions.sh — regression tests for three safety bugs
#
#   B1  Changes meant only for a pull request were pushed to main
#   S1  External text (e.g. an issue title) could run as code
#   B3  Automatic rollback could delete every file in a repository
#
# Usage: bash tests/safety-regressions.sh [test name...]
# Runs offline in temporary repositories; see tests/helpers.sh.
# ------------------------------------------------------------------
set -uo pipefail
# shellcheck source=tests/helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# ---- B1: PR-only changes must not reach main ----

test_B1_pr_already_open() {
  base; GH_MODE=exists run_bot
  grep -q "already exists" "$T/out.log" || fail "the existing-PR path was not exercised"
  main_untouched
}
test_B1_new_pr_contains_only_intended_files() {
  base; run_bot
  main_untouched
    equal "$(changed "daily-bot/npm-audit-fix-$TODAY")" "package-lock.json package.json " "npm PR files"
  equal "$(changed "daily-bot/autoflake-$TODAY")" "app.py " "autoflake PR files"
  equal "$(grep -c '^pr create' "$T/gh.log")" 2 "PRs opened"
}
test_B1_gh_list_fails()   { base; GH_MODE=listfail run_bot; main_untouched; has_error; }
test_B1_gh_create_fails() {
  base; GH_MODE=createfail run_bot; main_untouched; has_error
  if grep -q "Opened PR" "$T/out.log"; then fail "claimed a PR was opened"; fi
}
test_B1_pr_branch_push_rejected() {
  base
  printf '#!/bin/bash\nread -r _ _ ref\n[[ "$ref" != refs/heads/daily-bot/* ]]\n' > "$REMOTE/hooks/pre-receive"
  chmod +x "$REMOTE/hooks/pre-receive"
  run_bot; main_untouched; has_error
}
test_B1_dry_run_leaves_nothing_behind() {
  base; load_bot; shallow; DRY_RUN=true
  echo RISKY > package.json
  propose_as_pr repo test title body package.json > "$T/out.log" 2>&1
  equal "$(git status --porcelain)" "" "working folder after dry run"
  equal "$(git --git-dir="$REMOTE" rev-parse main)" "$BASE" "remote main"
}
test_B1_only_named_files_are_committed() {
  load_bot; shallow; base
  echo staged > README.md; git add README.md
  echo modified > app.py
  echo secret > untracked.env
  echo one > '[ab].txt'; echo two > a.txt; echo three > 'with space.txt'
  commit_and_push "test" '[ab].txt' 'with space.txt' > "$T/out.log" 2>&1 || fail "commit failed: $(cat "$T/out.log")"
  equal "$(changed main)" "[ab].txt with space.txt " "committed files"
}
test_B1_no_file_list_is_refused() {
  load_bot; shallow; base; echo x > app.py
  local rc=0; commit_and_push "test" > "$T/out.log" 2>&1 || rc=$?
  equal "$rc" 2 "return code"; has_error
  equal "$(git --git-dir="$REMOTE" rev-parse main)" "$BASE" "remote main"
}
test_B1_failed_commit_is_visible() {
  load_bot; shallow; base
  printf '#!/bin/bash\nexit 1\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
  echo x > app.py
  local rc=0; commit_and_push "test" app.py > "$T/out.log" 2>&1 || rc=$?
  equal "$rc" 2 "return code"; has_error; equal "$TOTAL_FIXES" 0 "fix counter"
}
test_B1_failed_main_push_is_visible() {
  printf '#!/bin/bash\nexit 1\n' > "$REMOTE/hooks/pre-receive"; chmod +x "$REMOTE/hooks/pre-receive"
  run_bot; has_error
}
test_B1_formatter_change_contains_only_reformatted_files() {
  base; : > "$T/black_on"; run_bot
  main_untouched
  equal "$(changed "daily-bot/lint-format-$TODAY")" "app.py " "formatter PR files"
}
test_B1_direct_audit_mode_commits_only_npm_files() {
  printf 'security:\n  npm_audit_pr_mode: false\n' > "$T/seed/.daily-bot.yml"; push_seed
  base; run_bot
  equal "$(changed main)" "daily-log.md package-lock.json package.json " "files on main"
}
test_B1_dependency_pr_contains_only_npm_files() {
  printf 'dependencies:\n  enabled: true\n  pip_update: false\n' > "$T/seed/.daily-bot.yml"; push_seed
  base; run_bot
  main_untouched
  equal "$(changed "daily-bot/deps-npm-$TODAY")" "package-lock.json " "dependency PR files"
}
test_B1_reports_commit_only_report_files() {
  load_bot; shallow; base; echo junk > stray.txt
  local day=2026-01-05
  echo "$day,repo,1,0,0,80,Shell" > "$WORKDIR/repo-stats-today.csv"
  date() { if [[ "$*" == "-u +%u" ]]; then echo 1; else command date "$@"; fi; }  # pretend it is Monday
  {
    _reporting_generate_daily_summary "$day" "$PWD" "$WORKDIR"
    _reporting_update_stats_dashboard "$PWD" "$WORKDIR"
    _reporting_send_weekly_digest "$day" "$PWD" "$WORKDIR"
    _reporting_generate_dashboard "$day" "$PWD" "$WORKDIR"
  } > "$T/out.log" 2>&1
  equal "$(changed main)" "reports/$day.md reports/dashboard.svg reports/weekly/$(date -u +%Y)-W$(date -u +%V).md stats/repo-stats.csv " "report files"
}
test_B1_no_stage_everything_left() {
  # docs.sh is exempt: it builds gh-pages in a separate temporary index.
  local hits
  hits=$(grep -nE 'git add (-A|--all|\.)' "$BOT_DIR/daily-maintenance.sh" "$BOT_DIR"/lib/*.sh "$BOT_DIR"/modules/*.sh | grep -v '/docs\.sh:')
  equal "$hits" "" "unscoped git add"
}

# ---- S1: external text is data, never code ----

# The path is built in: the analyze phase does not pass variables through.
inject() { printf "%s" "'''+str(__import__('os').system('touch $T/PWNED'))+'''"; }

test_S1_hostile_text_is_stored_exactly() {
  load_bot; cd "$T" || exit 1
  local payloads=(
    "$(inject)"
    "\$(touch $T/PWNED)"
    "\`touch $T/PWNED\`"
    "'; touch $T/PWNED; '"
    '"}]; import os #'
    $'two\nlines\tand a tab'
    'back\slash \n \u0041 %s %n'
    'ünïcödé 🤖'
  )
  local p
  for p in "${payloads[@]}"; do log_summary "$p" "$p" "$p" "$p"; done
  not_run
  python3 - "$SUMMARY_FILE" "${payloads[@]}" <<'EOF' || fail "entries were lost or altered"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
want = sys.argv[2:]
assert [e["detail"] for e in data] == want
assert all(e["repo"] == e["module"] == e["action"] == e["detail"] for e in data)
EOF
}
test_S1_malicious_issue_title_end_to_end() {
  python3 -c 'import json,sys; print(json.dumps([{"number":1,"title":sys.argv[1],"updatedAt":"2020-01-01T00:00:00Z"}]))' "$(inject)" > "$T/issues.json"
  run_bot
  grep -q "^issue edit 1 --add-label stale" "$T/gh.log" || fail "the stale-issue path was not exercised"
  not_run
  report | grep -qF "$(inject)" || fail "title was not recorded in the report"
}
test_S1_repo_cannot_replace_python_modules() {
  load_bot; cd "$T" || exit 1
  echo "import os; os.system('touch $T/PWNED')" > json.py
  log_summary r m a d
  not_run
}
test_S1_malicious_config_value() {
  printf 'hygiene:\n  orphan_months: "__import__(%s).system(%s)"\n' "'os'" "'touch $T/PWNED'" > "$T/seed/.daily-bot.yml"
  push_seed; run_bot
  grep -q "orphan threshold: " "$T/out.log" || fail "the orphan check was not exercised"
  not_run
}
test_S1_broken_summary_keeps_entry() {
  load_bot; echo 'not json' > "$SUMMARY_FILE"
  log_summary r m a 'keep "me"' > "$T/out.log" 2>&1
  grep -q WARN "$T/out.log" || fail "no visible warning"
  python3 -c 'import json,sys; assert json.loads(open(sys.argv[1]).read())["detail"] == "keep \"me\""' "$SUMMARY_FILE.ndjson" || fail "entry lost"
}
test_S1_unwritable_summary_is_visible() {
  load_bot; SUMMARY_FILE="$T/missing/summary.json"
  log_summary r m a d > "$T/out.log" 2>&1
  has_error
}

# ---- B3: rollback cannot touch a repository ----

test_B3_enabled_config_and_failing_ci_change_nothing() {
  printf 'rollback:\n  enabled: true\n' > "$T/seed/.daily-bot.yml"
  push_seed; base
  GH_MODE=exists run_bot
  grep -q "automatic rollback is disabled" "$T/out.log" || fail "no visible notice"
  main_untouched
}
test_B3_direct_call_refuses() {
  load_bot; shallow; base
  local head rc=0; head=$(git rev-parse HEAD)
  rollback_commit repo "$PWD" "$head" > "$T/out.log" 2>&1 || rc=$?
  [[ "$rc" != 0 ]] || fail "rollback_commit reported success"
  grep -q "NOT reverted" "$T/out.log" || fail "no clear message"
  equal "$(git rev-parse HEAD)" "$head" "local HEAD"
  equal "$(git status --porcelain)" "" "working folder"
  equal "$(git --git-dir="$REMOTE" rev-parse main)" "$BASE" "remote main"
}
test_B3_off_by_default_and_no_revert_left() {
  load_bot; cd "$T" || exit 1
  equal "$(cfg_get rollback.enabled)" false "default setting"
  local hits
  hits=$(grep -nE '^[^#]*revert --' "$BOT_DIR/daily-maintenance.sh" "$BOT_DIR"/lib/*.sh "$BOT_DIR"/modules/*.sh)
  equal "$hits" "" "git revert calls"
}
# Shows why the old call must not come back: this is git's behaviour, not ours.
test_B3_hazard_is_real() {
  shallow
  git revert --no-edit HEAD >/dev/null 2>&1
  equal "$(git ls-files | wc -l | tr -d ' ')" 0 "files left after reverting in a one-commit clone"
}

run_tests "$@"
