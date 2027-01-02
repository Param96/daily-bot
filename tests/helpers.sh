#!/usr/bin/env bash
# ------------------------------------------------------------------
# tests/helpers.sh — shared sandbox for the regression suites
#
# Everything happens in temporary local repositories. gh, npm and the other
# tools are fakes, and git may only use local files, so nothing can reach
# GitHub. Sourced by the suites; defines no tests itself.
#
# Set BOT_DIR to test another copy of the bot.
# ------------------------------------------------------------------
# shellcheck disable=SC2034,SC2317

BOT_DIR="${BOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ROOT=$(cd "$(mktemp -d)" && pwd -P)
trap 'chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT

REAL_PYTHON=$(command -v python3)
REAL_JQ=$(command -v jq || true)
TODAY=$(date -u +%Y-%m-%d)
BIN="$ROOT/bin"
mkdir -p "$BIN" "$ROOT/home" "$ROOT/results"
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN PAT_TOKEN WEBHOOK_URL GITHUB_ACTIONS GITHUB_STEP_SUMMARY GITHUB_REPOSITORY

fake() { cat > "$BIN/$1"; chmod +x "$BIN/$1"; }

# Real Python, except that virtual environments are faked to keep tests fast.
fake python3 <<EOF
#!/bin/bash
if [[ "\$*" == *"-m venv"* ]]; then
  for dir in "\$@"; do :; done
  mkdir -p "\$dir/bin"
  printf '#!/bin/bash\n[[ "\$*" == *pytest* && -e "%s/pytest_fails" ]] && exit 1\nexit 0\n' "\$T" > "\$dir/bin/python"
  chmod +x "\$dir/bin/python"
  exit 0
fi
exec "$REAL_PYTHON" "\$@"
EOF

# GH_MODE: exists | none | listfail | createfail | apifail
fake gh <<EOF
#!/bin/bash
REAL_JQ="$REAL_JQ"
EOF
cat >> "$BIN/gh" <<'EOF'
echo "$*" >> "$T/gh.log"
filter="" previous=""
for arg in "$@"; do [[ "$previous" == --jq ]] && filter="$arg"; previous="$arg"; done
case "$1 $2" in
  "pr list")
    if [[ "$*" != *headRefName* ]]; then echo '[]'; exit 0; fi
    case "$GH_MODE" in
      exists)   heads='[{"number":7,"headRefName":"daily-bot/npm-audit-fix-2026-01-01"},{"number":8,"headRefName":"daily-bot/autoflake-2026-01-01"}]' ;;
      listfail) echo "fake gh: cannot list PRs" >&2; exit 1 ;;
      *)        heads='[{"number":9,"headRefName":"someone/else"}]' ;;
    esac
    "$REAL_JQ" -r "$filter" <<< "$heads" ;;
  "pr create")
    [[ "$GH_MODE" == createfail ]] && { echo "fake gh: cannot create PR" >&2; exit 1; }
    cat .git/config >> "$T/clone-config.log"
    printf 'protocol=https\nhost=github.com\n\n' | git credential fill >> "$T/credential.log" 2>&1
    printf '%s\n' "$@" >> "$T/pr-create.log"
    echo "https://example.invalid/pull/1" ;;
  "issue list") cat "$T/issues.json" 2>/dev/null || echo '[]' ;;
  "issue edit") exit 0 ;;
  "api users/"*)
    [[ "$GH_MODE" == apifail ]] && { echo "fake gh: API down" >&2; exit 1; }
    "$REAL_JQ" -r "$filter" "$T/repos.json" ;;
  "api repos"*check-runs) echo '{"total":1,"conclusion":["failure"],"status":["completed"]}' ;;
  *) exit 1 ;;
esac
EOF

fake npm <<'EOF'
#!/bin/bash
echo "npm $*" >> "$T/npm.log"
# The repo's own code: runs during build and test, like a real script would.
run_repo_code() { if [[ -f evil.sh ]]; then bash ./evil.sh; fi; }
case "$1" in
  audit)
    sed 's/"name"/"risky":true,"name"/' package.json > package.json.new && mv package.json.new package.json
    echo '{"lock":"risky"}' > package-lock.json
    mkdir -p node_modules && echo junk > node_modules/junk.js
    echo "fixed 1 of 1 vulnerability" ;;
  outdated) echo '{"left-pad":{"current":"1.0.0","wanted":"1.1.0","latest":"2.0.0"}}' ;;
  update) echo '{"lock":"updated"}' > package-lock.json; echo junk > npm-debug.log ;;
  run|test)
    run_repo_code
    if [[ -e "$T/tests_always_fail" ]]; then exit 1; fi
    if [[ -e "$T/risky_change_fails" ]] && grep -q risky package.json; then exit 1; fi ;;
esac
exit 0
EOF

fake autoflake <<'EOF'
#!/bin/bash
echo 'print("autoflake was here")' > app.py
EOF

# Reformats app.py and leaves a stray file, only in tests that ask for it.
fake black <<'EOF'
#!/bin/bash
[[ -e "$T/black_on" ]] || exit 0
echo 'print("formatted")' > app.py
echo junk > black-cache.tmp
EOF

fake curl <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$T/curl.log"
[[ ! -e "$T/webhook_down" ]]
EOF

for tool in lychee gitleaks; do
  printf '#!/bin/bash\nexit 0\n' | fake "$tool"
done

export HOME="$ROOT/home" GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GH_USER=example GH_MODE=none DRY_RUN=false
export ALLOW_LOCAL_ANALYSIS=true  # the sandbox is disposable
export SCRIPT_DIR="$BOT_DIR"

# ---- Sandbox ----

PACKAGE='{"name":"app","scripts":{"test":"run tests"}}'

# Create a remote repo with one commit on main. Usage: new_remote name
new_remote() {
  git init -q --bare "$T/remotes/$1.git"
  git clone -q "file://$T/remotes/$1.git" "$T/seed-$1" 2>/dev/null
  (
    cd "$T/seed-$1" || exit 1
    echo "# $1" > README.md
    echo MIT > LICENSE
    git add . && git commit -qm "init" && git push -q origin HEAD:main
  )
}

new_sandbox() {
  export T="$ROOT/$1"
  # Different in every test: tests run in parallel, and one that lists all
  # processes can see the tokens of the others.
  TOKEN="SECRET-WRITE-TOKEN-$1-$RANDOM$RANDOM"
  export WORKDIR="$T/work" SUMMARY_FILE="$T/work/summary.json"
  export GIT_CONFIG_GLOBAL="$T/gitconfig" EXCLUDE_FILE="$T/exclude.txt"
  mkdir -p "$T/work" "$T/remotes" "$T/bin"
  : > "$EXCLUDE_FILE"; : > "$T/gh.log"
  echo '[]' > "$SUMMARY_FILE"

  # The analyze phase wipes the environment, so each fake gets T built in.
  local tool
  for tool in "$BIN"/*; do
    printf '#!/bin/bash\nexport T="%s"\nexec "%s" "$@"\n' "$T" "$tool" > "$T/bin/$(basename "$tool")"
  done
  chmod +x "$T"/bin/*
  export PATH="$T/bin:/usr/bin:/bin"

  git config --global user.name tester
  git config --global user.email tester@example.invalid
  git config --global init.defaultBranch main
  git config --global "url.file://$T/remotes/.insteadOf" "https://github.com/example/"

  new_remote daily-bot
  new_remote example  # profile README repo
  new_remote repo
  REMOTE="$T/remotes/repo.git"
  mv "$T/seed-repo" "$T/seed"
  cd "$T/seed" || exit 1
  echo "$PACKAGE" > package.json
  echo '{"lock":"original"}' > package-lock.json
  printf 'import os\nprint("original")\n' > app.py
  mkdir tests && echo 'def test_ok(): pass' > tests/test_app.py
  git add . && git commit -qm "fix: second commit" && git push -q origin HEAD:main
  export REPOS_JSON='["repo"]'
}

push_seed()   { git -C "$T/seed" add -A && git -C "$T/seed" commit -qm "fix: config" && git -C "$T/seed" push -q origin HEAD:main; }
load_bot()    { source "$BOT_DIR/lib/utils.sh"; source "$BOT_DIR/lib/changes.sh"; local m; for m in "$BOT_DIR"/modules/*.sh; do source "$m"; done; }
shallow()     { git clone -q --depth 1 "file://$REMOTE" "$T/clone" && cd "$T/clone" || exit 1; }
remote_file() { git --git-dir="$REMOTE" show "$1:$2"; }

# Run the phases as the workflow does: only publish gets the token.
run_analyze() { bash "$BOT_DIR/daily-maintenance.sh" analyze "${1:-repo}" "$T/results" > "$T/analyze-${1:-repo}.log" 2>&1; }
run_publish() { GH_TOKEN="$TOKEN" bash "$BOT_DIR/daily-maintenance.sh" publish "$T/results" > "$T/publish.log" 2>&1; }
run_bot()     { local rc=0; run_analyze || rc=1; run_publish || rc=1; cat "$T/analyze-repo.log" "$T/publish.log" > "$T/out.log"; return $rc; }

# Files changed on a remote branch compared with the original main commit.
changed()     { git --git-dir="$REMOTE" diff --name-only "$BASE" "$1" | tr '\n' ' '; }
base()        { BASE=$(git --git-dir="$REMOTE" rev-parse main); }
bot_branches() { git --git-dir="$REMOTE" for-each-ref --format='%(refname:short)' 'refs/heads/daily-bot/' | tr '\n' ' '; }
report()      { git --git-dir="$T/remotes/daily-bot.git" show "main:reports/$TODAY.md" 2>/dev/null; }

# ---- Assertions ----

fail()      { echo "      $*"; exit 1; }
equal()     { [[ "$1" == "$2" ]] || fail "$3: expected '$2', got '$1'"; }
has_error() { grep -q '\[ERROR\]' "$T/out.log" || fail "no visible [ERROR] in the output"; }
not_run()   { [[ ! -e "$T/PWNED" ]] || fail "injected code was executed"; }
main_untouched() {
  equal "$(changed main)" "daily-log.md " "files changed on main"
  equal "$(remote_file main package.json)" "$PACKAGE" "package.json on main"
}

# ---- Runner: each test has its own sandbox ----

run_tests() {
  local tests name running=0 passed=0 failed=0
  tests=$(declare -F | awk '$3 ~ /^test_/ {print $3}')
  if (( $# > 0 )); then tests="$*"; fi
  for name in $tests; do
    (
      new_sandbox "$name"
      "$name"
    ) > "$ROOT/results/$name.log" 2>&1 && : > "$ROOT/results/$name.ok" &
    running=$((running + 1))
    if (( running % ${TEST_JOBS:-6} == 0 )); then wait; fi
  done
  wait
  for name in $tests; do
    if [[ -e "$ROOT/results/$name.ok" ]]; then
      echo "PASS  $name"; passed=$((passed + 1))
    else
      echo "FAIL  $name"; tail -4 "$ROOT/results/$name.log"; failed=$((failed + 1))
    fi
  done
  echo "${passed} passed, ${failed} failed"
  (( failed == 0 ))
}
