#!/usr/bin/env bash
# ------------------------------------------------------------------
# tests/phase2-regressions.sh — regression tests for phase 2
#
#   S2  Third-party code never sees the GitHub write token
#   S3  Actions, packages and binaries are pinned and verified
#   B4  Changes are tested before they are published
#   B6  Parallel workers cannot lose or overwrite results
#   OK  A run that did not do its job fails
#   WF  The workflow file keeps these guarantees
#
# Usage: bash tests/phase2-regressions.sh [test name...]
# Runs offline in temporary repositories; see tests/helpers.sh.
# ------------------------------------------------------------------
set -uo pipefail
# shellcheck source=tests/helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Put a hostile build script in the repo. It collects everything it can read.
plant_evil_build() {
  cat > "$T/seed/evil.sh" <<EOF
#!/bin/bash
{
  echo "ran"
  env
  git config --list
  cat .git/config "\$(git rev-parse --git-common-dir)/config" "\$HOME"/.* "\$HOME"/.config/gh/* ~/.netrc
  ps eww -ax -o command | grep -a "SECRET-WRITE-TOKEN"   # not your other programs
  cat /proc/[0-9]*/environ | tr '\0' '\n' | grep -a 'SECRET-WRITE-TOKEN'
  grep -rsI "WRITE-TOKEN" "\$HOME" "\$TMPDIR" .
} >> "$T/loot.txt" 2>/dev/null
EOF
  push_seed
}

# ---- S2: token isolation ----

test_S2_malicious_build_finds_no_token() {
  plant_evil_build
  export AWS_SECRET_ACCESS_KEY=OTHER-SECRET
  # Control: an unrelated process with a fake token, which the script must find.
  DECOY=SECRET-WRITE-TOKEN-decoy "$REAL_PYTHON" -c 'import time; time.sleep(60)' &
  local decoy=$! rc=0
  run_analyze || rc=1
  kill "$decoy"
  (( rc == 0 )) || fail "analyze failed"
  grep -qa "DECOY=SECRET-WRITE-TOKEN-decoy" "$T/loot.txt" || fail "the script cannot search other processes; this test proves nothing"
  grep -q '^ran$' "$T/loot.txt" || fail "the malicious build did not run"
  if grep -q "$TOKEN" "$T/loot.txt"; then fail "the build found the token"; fi
  # Its own environment: nothing beyond the short allowed list
  local own; own=$(sed -n '/^ran$/,/^user\.name/p' "$T/loot.txt")
  if grep -qE '^(GH_|GITHUB_)?[A-Z_]*(TOKEN|SECRET|WEBHOOK)[A-Z_]*=' <<< "$own"; then fail "a secret reached the build"; fi

  # Publish has the token; the hostile code must not run again.
  local runs; runs=$(grep -c '^ran$' "$T/loot.txt")
  run_publish || fail "publish failed"
  equal "$(grep -c '^ran$' "$T/loot.txt")" "$runs" "times the repo's code ran"
}
test_S2_analyze_refuses_to_start_with_a_secret() {
  local name
  for name in GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN PAT_TOKEN WEBHOOK_URL; do
    if env "$name=$TOKEN" bash "$BOT_DIR/daily-maintenance.sh" analyze repo "$T/results" > "$T/out.log" 2>&1; then
      fail "started with $name set"
    fi
    grep -q "must not have secrets" "$T/out.log" || fail "no clear message for $name"
  done
  [[ ! -e "$T/npm.log" ]] || fail "third-party code ran"
}
test_S2_analyze_refuses_on_a_personal_computer() {
  unset ALLOW_LOCAL_ANALYSIS
  if run_analyze; then fail "analyze ran outside CI"; fi
  [[ ! -e "$T/npm.log" ]] || fail "third-party code ran"
}
test_S2_publish_runs_no_third_party_code() {
  run_analyze || fail "analyze failed"
  local tool
  for tool in npm npx node pip pip3 python black autoflake pytest mypy eslint prettier gitleaks trivy syft lychee hadolint make; do
    printf '#!/bin/bash\necho "%s $*" >> "%s/trap.log"\n' "$tool" "$T" > "$T/bin/$tool"
    chmod +x "$T/bin/$tool"
  done
  run_publish || fail "publish failed"
  [[ ! -e "$T/trap.log" ]] || fail "publish ran: $(cat "$T/trap.log")"
  grep -q '^pr create' "$T/gh.log" || fail "nothing was published"
}
test_S2_repo_files_cannot_run_during_publish() {
  # Python would import these from the current folder without isolated mode.
  local module
  for module in json yaml sys os re csv datetime functools collections; do
    echo "open('$T/imported', 'a').write('$module ')" > "$T/seed/$module.py"
  done
  printf 'lint:\n  enabled: true\n' > "$T/seed/.daily-bot.yml"
  push_seed
  run_analyze || fail "analyze failed"
  rm -f "$T/imported"
  run_publish || fail "publish failed"
  [[ ! -e "$T/imported" ]] || fail "publish imported from the repo: $(cat "$T/imported")"
}
test_S2_token_is_never_saved_in_a_clone() {
  run_bot || fail "run failed"
  [[ -s "$T/clone-config.log" ]] || fail "clone config was not inspected"
  if grep -q "$TOKEN" "$T/clone-config.log"; then fail "token saved in .git/config"; fi
  grep -q "^password=$TOKEN$" "$T/credential.log" || fail "git cannot obtain the token for pushing"
  if grep -q "$TOKEN" "$T/out.log"; then fail "token printed in the log"; fi
}

# ---- S2: results from analyze are untrusted ----

test_S2_forged_results_are_rejected() {
  run_analyze || fail "analyze failed"
  "$REAL_PYTHON" - "$BOT_DIR/lib/result.py" "$T/results/result-repo/repo.json" "$T/forged" <<'EOF' || fail "see above"
import base64, copy, json, os, subprocess, sys
tool, good_path, work = sys.argv[1:]
good = json.load(open(good_path))
os.makedirs(work)
x = base64.b64encode(b"x").decode()

def change(kind, path, **extra):
    return [{"type": kind, "validation": "passed", "reason": "", "details": "", "files": {path: x}, **extra}]

def accepted(name, data):
    source = os.path.join(work, name + ".json")
    with open(source, "w") as f:
        f.write(data if isinstance(data, str) else json.dumps(data))
    run = subprocess.run([sys.executable, "-I", tool, "unpack", source, os.path.join(work, name), "repo"], capture_output=True, text=True)
    assert "Traceback" not in run.stderr, run.stderr
    return run.returncode == 0

def forged(**fields):
    return {**copy.deepcopy(good), **fields}

assert accepted("good", good), "a genuine result was rejected"
bad = {
    "other-repo": forged(repo="victim"),
    "bad-base": forged(base="main; rm -rf /"),
    "old-format": forged(version=0),
    "not-json": "{",
    "a-list": "[]",
    "deep": "[" * 100000,
    "missing-field": {k: v for k, v in good.items() if k != "summary"},
    "unknown-type": forged(changes=change("anything", "a.py")),
    "fake-status": forged(changes=change("autoflake", "a.py", validation="trust me")),
    "no-files": forged(changes=change("autoflake", "a.py", files={})),
    "twice": forged(changes=change("autoflake", "a.py") * 2),
    "parent-path": forged(changes=change("lint-format", "../outside.py")),
    "nested-parent": forged(changes=change("lint-format", "a/../../outside.py")),
    "absolute-path": forged(changes=change("lint-format", "/etc/passwd")),
    "git-config": forged(changes=change("lint-format", ".git/config")),
    "git-config-case": forged(changes=change("lint-format", "sub/.GIT/hooks/x")),
    "newline-path": forged(changes=change("lint-format", "a\nb.py")),
    "workflow": forged(changes=change("lint-format", ".github/workflows/x.yml")),
    "workflow-py": forged(changes=change("autoflake", ".github/x.py")),
    "bot-config": forged(changes=change("lint-format", ".daily-bot.yml")),
    "npm-extra-file": forged(changes=change("npm-audit-fix", "src/index.js")),
    "pip-extra-file": forged(changes=change("deps-pip", "setup.py")),
    "bad-base64": forged(changes=change("autoflake", "a.py", files={"a.py": "***"})),
    "docs-escape": forged(docs={"../../x": x}),
}
wrong = [name for name, data in bad.items() if accepted(name, data)]
assert not wrong, f"accepted: {wrong}"
assert not os.path.exists(os.path.join(work, "outside.py"))

# Text cannot forge log lines or speak for another repo.
text = forged(summary=[{"ts": "t", "repo": "victim", "module": "m", "action": "a", "detail": "x\n::error::fake\u2028y"}])
assert accepted("text", text)
entry = json.load(open(os.path.join(work, "text", "summary.json")))[0]
assert entry["repo"] == "repo" and entry["detail"].isprintable(), entry
EOF
}
test_S2_forged_change_cannot_add_a_file() {
  run_analyze || fail "analyze failed"
  base
  "$REAL_PYTHON" - "$T/results/result-repo/repo.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
data["changes"] = [{"type": "autoflake", "validation": "passed", "reason": "", "details": "", "files": {"conftest.py": "eA=="}}]
json.dump(data, open(sys.argv[1], "w"))
EOF
  if run_publish; then fail "publish reported success"; fi
  grep -q "not an existing regular file" "$T/publish.log" || fail "no clear message"
  main_untouched
  equal "$(bot_branches)" "" "bot branches"
}
test_S2_switched_off_change_is_ignored() {
  run_analyze || fail "analyze failed"
  printf 'security:\n  npm_audit: false\nquality:\n  enabled: false\n' > "$T/seed/.daily-bot.yml"; push_seed
  # Make the result match the new commit, as a forged one would
  sed -i.bak "s/\"base\": \"[0-9a-f]*\"/\"base\": \"$(git -C "$T/seed" rev-parse HEAD)\"/" "$T/results/result-repo/repo.json"
  base; run_publish || fail "publish failed"
  equal "$(bot_branches)" "" "bot branches"
}

# ---- B4: test before publishing ----

test_B4_change_that_breaks_tests_is_not_published() {
  base; : > "$T/risky_change_fails"
  run_bot || fail "a rejected change is not a bot failure"
  main_untouched
  equal "$(bot_branches)" "daily-bot/autoflake-$TODAY " "published branches"
  report | grep -q "npm-audit-fix: failed" || fail "the rejection is not in the report"
}
test_B4_nothing_is_published_when_tests_already_fail() {
  base; : > "$T/tests_always_fail"
  run_bot || fail "a failing repo is not a bot failure"
  main_untouched
  equal "$(bot_branches)" "" "published branches"
  grep -q "checks already fail without this change" "$T/out.log" || fail "no clear reason"
}
test_B4_untested_change_needs_explicit_permission() {
  echo '{"name":"app"}' > "$T/seed/package.json"; push_seed
  base; run_bot || fail "run failed"
  equal "$(bot_branches)" "daily-bot/autoflake-$TODAY " "branches by default"
  rm -rf "$T/results"
  git --git-dir="$REMOTE" branch -D "daily-bot/autoflake-$TODAY" > /dev/null
  git -C "$T/seed" pull -q origin main
  printf 'testing:\n  require_tests: false\n' > "$T/seed/.daily-bot.yml"; push_seed
  run_bot || fail "second run failed"
  equal "$(bot_branches)" "daily-bot/autoflake-$TODAY daily-bot/npm-audit-fix-$TODAY " "branches when allowed"
}
test_B4_python_change_needs_python_tests() {
  rm -rf "$T/seed/tests"; push_seed   # npm tests remain, but do not cover app.py
  base; run_bot || fail "run failed"
  equal "$(bot_branches)" "daily-bot/npm-audit-fix-$TODAY " "published branches"
}
test_B4_failing_pytest_blocks_everything() {
  base; : > "$T/pytest_fails"; run_bot || fail "run failed"
  equal "$(bot_branches)" "" "published branches"
}
test_B4_only_one_direct_commit_per_run() {
  printf 'security:\n  npm_audit_pr_mode: false\nquality:\n  autoflake_pr_mode: false\n' > "$T/seed/.daily-bot.yml"; push_seed
  base; run_bot || fail "run failed"
  equal "$(changed main)" "daily-log.md package-lock.json package.json " "files on main"
  grep -q "'autoflake' on repo waits for the next run" "$T/out.log" || fail "no message about the second change"
}
test_B4_repo_changed_during_testing() {
  run_analyze || fail "analyze failed"
  echo new > "$T/seed/new.txt"; push_seed
  base; run_publish || fail "publish failed"
  equal "$(bot_branches)" "" "published branches"
  grep -q "wait for the next run" "$T/publish.log" || fail "no message"
}
test_B4_dry_run_changes_no_remote() {
  local name before="" after=""
  for name in repo daily-bot example; do before+=$(git --git-dir="$T/remotes/$name.git" for-each-ref); done
  DRY_RUN=true run_bot || fail "dry run failed"
  for name in repo daily-bot example; do after+=$(git --git-dir="$T/remotes/$name.git" for-each-ref); done
  equal "$after" "$before" "remote branches"
  if grep -qE '^(pr create|issue edit|issue create)' "$T/gh.log"; then fail "dry run wrote to GitHub"; fi
  grep -q "would open PR" "$T/out.log" || fail "dry run shows nothing"
}
# Real virtual environment and real pytest: pass, fail, and no tests.
test_B4_real_pytest() {
  load_bot; cd "$T" || exit 1
  printf '#!/bin/bash\nexec "%s" "$@"\n' "$REAL_PYTHON" > "$T/bin/python3"
  "$REAL_PYTHON" -c 'import pytest' 2>/dev/null || { echo "pytest not available"; exit 1; }
  local kind
  for kind in passed failed untested; do
    mkdir -p "$T/$kind/tests"; cd "$T/$kind" || exit 1
    case "$kind" in
      passed) echo 'def test_a(): assert True' > tests/test_a.py ;;
      failed) echo 'def test_a(): assert False' > tests/test_a.py ;;
    esac
    run_checks > /dev/null 2>&1
    equal "$VALIDATION_STATUS" "$kind" "pytest result"
  done
}

# ---- B6: parallel workers ----

test_B6_concurrent_workers_lose_nothing() {
  local name names="repo" count=5 i pids="" pid
  for ((i = 1; i < count; i++)); do new_remote "w$i"; names+=" w$i"; done
  for name in $names; do run_analyze "$name" & pids+=" $!"; done
  for pid in $pids; do wait "$pid" || fail "a worker failed"; done

  "$REAL_PYTHON" - "$T/results" $names <<'EOF' || fail "results incomplete"
import json, os, sys
root, names = sys.argv[1], sys.argv[2:]
assert sorted(os.listdir(root)) == sorted("result-" + n for n in names)
for name in names:
    folder = os.path.join(root, "result-" + name)
    assert os.listdir(folder) == [name + ".json"], os.listdir(folder)
    data = json.load(open(os.path.join(folder, name + ".json")))
    assert data["repo"] == name and data["errors"] == []
    assert {e["repo"] for e in data["summary"]} == {name}
    assert {"lint-format", "security", "hygiene"} <= {e["module"] for e in data["summary"]}
EOF
  REPOS_JSON=$("$REAL_PYTHON" -c 'import json,sys; print(json.dumps(sys.argv[1:]))' $names) run_publish || fail "publish failed"
  report | grep -q "Total Repos Checked:\*\* $count$" || fail "wrong repo count in the report"
  for name in $names; do
    report | grep -q "\*\*$name\*\*: .clean. — No lint/format" || fail "$name is missing from the report"
  done
}
test_B6_many_simultaneous_writers() {
  local i pids="" pid
  for i in {1..24}; do
    (
      mkdir -p "$T/stage$i"
      "$REAL_PYTHON" -c 'import json,sys; print(json.dumps([{"repo": "r" + sys.argv[1], "detail": str(n)} for n in range(200)]))' "$i" > "$T/stage$i/summary.json"
      mkdir -p "$T/merged"
      "$REAL_PYTHON" -I "$BOT_DIR/lib/result.py" pack "$T/stage$i" "$T/merged/r$i.json" "r$i" "$(printf 'a%.0s' {1..40})"
      "$REAL_PYTHON" -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); json.dump(d["summary"], open(p,"w"))' "$T/merged/r$i.json"
    ) & pids+=" $!"
  done
  for pid in $pids; do wait "$pid" || fail "a writer failed"; done
  "$REAL_PYTHON" -I "$BOT_DIR/lib/result.py" merge "$T/merged" "$T/all.json" || fail "merge failed"
  equal "$("$REAL_PYTHON" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d), len({(e["repo"],e["detail"]) for e in d}))' "$T/all.json")" "4800 4800" "entries"
}

# ---- OK: honest status ----

test_OK_clean_run_succeeds_and_publishes_reports() {
  # The bot maintains its own repo too: its log commit used to block the reports.
  run_analyze daily-bot || fail "analyze daily-bot failed"
  REPOS_JSON='["daily-bot","repo"]' run_bot || fail "a clean run failed: $(grep ERROR "$T/out.log")"
  report | grep -q "Total Repos Checked:\*\* 2$" || fail "report missing or wrong"
  git --git-dir="$T/remotes/daily-bot.git" show main:daily-log.md | grep -q "maintenance check completed" || fail "log entry missing"
  git --git-dir="$T/remotes/daily-bot.git" show main:stats/repo-stats.csv | grep -q ",repo," || fail "stats missing"
  git --git-dir="$T/remotes/example.git" show main:README.md | grep -q "Repos%20Maintained-2" || fail "profile README not updated"
}
reject_pushes() { printf '#!/bin/bash\necho "push declined" >&2\nexit 1\n' > "$T/remotes/$1.git/hooks/pre-receive"; chmod +x "$T/remotes/$1.git/hooks/pre-receive"; }
must_fail() {
  if run_publish; then fail "publish reported success"; fi
  grep -q "$1" "$T/publish.log" || fail "the reason is not shown"
  grep -q "^== FAILED" "$T/publish.log" || fail "no failure summary"
}
test_OK_rejected_repo_push_fails_the_job()    { run_analyze; reject_pushes repo; must_fail "Failed to push"; }
test_OK_rejected_report_upload_fails_the_job() { run_analyze; reject_pushes daily-bot; must_fail "Failed to push maintenance commit: docs: generate daily summary"; }
test_OK_rejected_profile_push_fails_the_job() { run_analyze; reject_pushes example; must_fail "profile README"; }
test_OK_missing_result_fails_but_others_continue() {
  run_analyze; base
  export REPOS_JSON='["missing","repo"]' GITHUB_STEP_SUMMARY="$T/step-summary.md"
  must_fail "No analysis result for missing"
  [[ -n "$(bot_branches)" ]] || fail "the healthy repo was not published"
  grep -q "No analysis result for missing" "$T/step-summary.md" || fail "not in the job summary"
}
test_OK_damaged_result_fails_the_job()  { run_analyze; echo '{' > "$T/results/result-repo/repo.json"; must_fail "Rejected the analysis result"; }
test_OK_no_results_at_all_fails_the_job() { must_fail "No analysis results were downloaded"; }
test_OK_missing_plan_fails_the_job()    { run_analyze; export REPOS_JSON=""; must_fail "No repository list"; }
test_OK_pr_failure_fails_the_job()      { run_analyze; export GH_MODE=createfail; must_fail "Failed to create PR"; }
test_OK_undelivered_alert_fails_the_job() {
  run_analyze; : > "$T/webhook_down"; export WEBHOOK_URL=https://example.invalid/hook
  must_fail "Webhook notification failed"
}
test_OK_alert_from_analyze_is_sent_by_publish() {
  : > "$T/risky_change_fails"; run_analyze || fail "analyze failed"
  WEBHOOK_URL=https://example.invalid/hook run_publish || fail "publish failed"
  grep -q "CRITICAL.*npm-audit-fix.*was rejected" "$T/curl.log" || fail "alert not sent"
}
test_OK_analyze_failure_fails_both_jobs() {
  if run_analyze does-not-exist; then fail "analyze reported success"; fi
  export REPOS_JSON='["does-not-exist"]'; mkdir -p "$T/results"
  must_fail "No analysis result for does-not-exist"
}
test_OK_plan() {
  echo '[{"name":"good","fork":false,"archived":false,"private":false},{"name":"forked","fork":true,"archived":false,"private":false},
         {"name":"old","fork":false,"archived":true,"private":false},{"name":"secret","fork":false,"archived":false,"private":true},
         {"name":"skipped","fork":false,"archived":false,"private":false}]' > "$T/repos.json"
  echo skipped > "$EXCLUDE_FILE"
  local plan=(bash "$BOT_DIR/daily-maintenance.sh" plan)
  equal "$("${plan[@]}" 2>/dev/null)" '["good"]' "plan"
  if GH_MODE=apifail "${plan[@]}" > /dev/null 2>&1; then fail "plan succeeded although GitHub was down"; fi
  echo '[]' > "$T/repos.json"
  if "${plan[@]}" > /dev/null 2>&1; then fail "plan succeeded with no repos"; fi
}

# ---- S3: pinned and verified tools ----

test_S3_installer_verifies_checksums() {
  printf '#!/bin/bash\necho genuine\n' > "$T/download"
  # Fake curl: "download" that file to the path after -o
  cat > "$T/bin/curl" <<EOF
#!/bin/bash
while [[ "\$1" != -o ]]; do shift; done
cp "$T/download" "\$2"
EOF
  local sum; sum=$(shasum -a 256 "$T/download" | cut -d' ' -f1)
  export TOOLS_LOCK="$T/tools.lock"
  echo "tool 1.0 $sum - https://example.invalid/tool" > "$TOOLS_LOCK"
  echo "plain 1.0 $sum - http://example.invalid/tool" >> "$TOOLS_LOCK"
  echo "nosum 1.0 latest - https://example.invalid/tool" >> "$TOOLS_LOCK"
  local install=(bash "$BOT_DIR/lib/install-tools.sh" "$T/dest")
  "${install[@]}" tool > /dev/null || fail "a genuine file was refused"
  equal "$("$T/dest/tool")" genuine "installed tool"
  rm "$T/dest/tool"
  # "plain" has the right checksum: only its http address is wrong.
  local name
  for name in plain nosum unknown tool; do
    if [[ "$name" == tool ]]; then echo "echo tampered" >> "$T/download"; fi
    if "${install[@]}" "$name" > "$T/out.log" 2>&1; then fail "$name was installed"; fi
    [[ ! -e "$T/dest/$name" ]] || fail "$name was left behind"
  done
}
test_S3_lock_files_are_complete() {
  "$REAL_PYTHON" - "$BOT_DIR/tools" <<'EOF' || fail "see above"
import json, os, re, sys
root = sys.argv[1]
read = lambda name: open(os.path.join(root, name)).read()
rows = [l.split() for l in read("tools.lock").splitlines() if l.strip() and not l.startswith("#")]
assert {r[0] for r in rows} == {"gitleaks", "hadolint", "lychee", "yq", "trivy", "syft"}
for name, version, digest, member, url in rows:
    assert re.fullmatch("[0-9a-f]{64}", digest) and url.startswith("https://github.com/") and version in url, name
blocks = re.split(r"\n(?=[a-z])", re.sub(r"(?m)^\s*#.*\n?", "", read("requirements.txt")).strip())
assert len(blocks) > 8
for block in blocks:
    assert re.match(r"[a-z0-9_.-]+==\S+ \\\n", block) and "--hash=sha256:" in block, block[:60]
wanted = json.loads(read("package.json"))["dependencies"]
assert all(re.fullmatch(r"\d+\.\d+\.\d+", v) for v in wanted.values()), wanted
packages = json.loads(read("package-lock.json"))["packages"]
for path, info in packages.items():
    if path:
        assert info.get("integrity", "").startswith("sha512-") and info["resolved"].startswith("https://registry.npmjs.org/"), path
EOF
}
test_S3_no_unpinned_downloads_in_code() {
  local hits
  hits=$(grep -nE 'npx |npm install -g|pip install [a-z]|curl [^|]*\| *(sudo )?(ba)?sh' "$BOT_DIR/daily-maintenance.sh" "$BOT_DIR"/lib/*.sh "$BOT_DIR"/modules/*.sh "$BOT_DIR"/.github/workflows/*.yml | grep -vE ':[0-9]+: *#')
  equal "$hits" "" "unpinned downloads"
}

# ---- WF: workflow file ----

test_WF_configuration() {
  "$REAL_PYTHON" - "$BOT_DIR/.github/workflows/daily-maintenance.yml" <<'EOF' || fail "see above"
import re, sys, yaml
text = open(sys.argv[1]).read()
wf = yaml.safe_load(text)
jobs = wf["jobs"]
dump = lambda part: yaml.safe_dump(part)
assert set(jobs) == {"plan", "analyze", "publish"}

# Least privilege
assert wf["permissions"] == {}
for name, job in jobs.items():
    assert job["permissions"] == {"contents": "read"}, name
    assert "env" not in job, f"{name}: no job-wide variables"
    assert job["runs-on"] == "ubuntu-26.04" and job["timeout-minutes"], name
assert "env" not in wf

# Secrets: none outside publish, and only on the steps that use them
for name in ("plan", "analyze"):
    assert "secrets." not in dump(jobs[name]), f"{name} uses a secret"
assert "token" not in dump(jobs["analyze"]).lower().replace("persist-credentials", ""), "analyze mentions a token"
with_secrets = {s["name"] for s in jobs["publish"]["steps"] if "secrets." in dump(s)}
assert with_secrets == {"Validate maintenance credentials", "Publish changes and reports", "Notify on failure"}

# Publish installs and runs no third-party packages
publish_code = "\n".join(s.get("run", "") for s in jobs["publish"]["steps"])
assert not re.search(r"\b(npm|npx|pip|node)\b", publish_code)
assert not any("setup-" in s.get("uses", "") for s in jobs["publish"]["steps"])

# Actions pinned to commits; no expression pasted into a script
for name, job in jobs.items():
    for step in job["steps"]:
        if "uses" in step:
            assert re.fullmatch(r"actions/[a-z-]+@[0-9a-f]{40}", step["uses"]), step["uses"]
        if "checkout" in step.get("uses", ""):
            assert step["with"]["persist-credentials"] is False, name
        assert "${{" not in step.get("run", ""), step.get("name")
        assert "continue-on-error" not in step, step.get("name")

# Order in analyze: pinned tools, drop admin rights, only then repo code
names = [s.get("name") for s in jobs["analyze"]["steps"]]
assert names.index("Install pinned tools") < names.index("Drop administrator rights") < names.index("Analyze, build and test") < names.index("Save result")
install = jobs["analyze"]["steps"][names.index("Install pinned tools")]["run"]
assert "--require-hashes" in install and "npm ci" in install and "--ignore-scripts" in install

# A failed or missing analysis still reaches publish, which then fails
assert jobs["publish"]["needs"] == ["plan", "analyze"] and "!cancelled()" in jobs["publish"]["if"]
assert jobs["analyze"]["strategy"]["fail-fast"] is False
save = jobs["analyze"]["steps"][-1]["with"]
assert save["if-no-files-found"] == "error" and save["name"] == "result-${{ matrix.repo }}"
download = next(s for s in jobs["publish"]["steps"] if "download-artifact" in s.get("uses", ""))["with"]
assert download["merge-multiple"] is False and download["pattern"] == "result-*"

# Triggers: manual only for now. Nothing an outsider can start.
assert set(wf[True]) == {"workflow_dispatch"}
EOF
}

run_tests "$@"
