#!/usr/bin/env bash
# ------------------------------------------------------------------
# modules/test-build.sh — Test and build validation module for daily-bot
#
# Analyze phase only. Called by lib/changes.sh for the original code and then
# for each automated change; only changes that pass are published.
#
# Entry point: run_checks [repo_name]   (cwd: the copy to check)
# ------------------------------------------------------------------

_run_with_timeout() {
  local timeout_sec="$1"
  shift
  if command -v timeout &>/dev/null; then
    timeout "$timeout_sec" "$@"
  elif command -v gtimeout &>/dev/null; then
    gtimeout "$timeout_sec" "$@"
  else
    "$@"
  fi
}

_has_npm_build_script() {
  [[ -f package.json ]] || return 1
  local py_cmd
  py_cmd=python3
  if [[ -n "$py_cmd" ]]; then
    "$py_cmd" -c "
import json, sys
try:
    with open('package.json') as f:
        data = json.load(f)
    sys.exit(0 if 'build' in data.get('scripts', {}) and data['scripts']['build'] else 1)
except Exception:
    sys.exit(1)
" 2>/dev/null && return 0
  fi

  if command -v jq &>/dev/null; then
    local script_val
    script_val=$(jq -r '.scripts.build // empty' package.json 2>/dev/null)
    if [[ -n "$script_val" && "$script_val" != "null" ]]; then
      return 0
    fi
  fi

  grep -q '"build":' package.json 2>/dev/null
}

_has_npm_test_script() {
  [[ -f package.json ]] || return 1
  local script_val=""
  local py_cmd
  py_cmd=python3

  if [[ -n "$py_cmd" ]]; then
    script_val=$("$py_cmd" -c "
import json, sys
try:
    with open('package.json') as f:
        data = json.load(f)
    print(data.get('scripts', {}).get('test', ''))
except Exception:
    pass
" 2>/dev/null)
  fi

  if [[ -z "$script_val" ]] && command -v jq &>/dev/null; then
    script_val=$(jq -r '.scripts.test // empty' package.json 2>/dev/null)
  fi

  if [[ -z "$script_val" ]]; then
    script_val=$(grep -o '"test":\s*"[^"]*"' package.json 2>/dev/null | head -1)
  fi

  if [[ -z "$script_val" || "$script_val" == "null" ]]; then
    return 1
  fi

  # Check if test script is the default placeholder: echo "Error: no test specified" && exit 1
  if echo "$script_val" | grep -qi "no test specified"; then
    return 1
  fi

  return 0
}

_has_pytest_config_or_tests() {
  [[ -d "tests" ]] && return 0
  [[ -f "pytest.ini" ]] && return 0
  if [[ -f "pyproject.toml" ]] && grep -q '\[tool\.pytest' pyproject.toml 2>/dev/null; then
    return 0
  fi
  if find . -maxdepth 3 -name 'test_*.py' 2>/dev/null | grep -q .; then
    return 0
  fi
  return 1
}

# Run the repo's own build and tests in the current folder.
# Sets VALIDATION_STATUS (passed | failed | untested), VALIDATION_REASON,
# CHECKED_NODE and CHECKED_PYTHON. With a repo name, also records each result.
run_checks() {
  local report_as="${1:-}"
  VALIDATION_STATUS=untested
  VALIDATION_REASON="no build or tests found"
  CHECKED_NODE=false
  CHECKED_PYTHON=false

  if ! module_enabled "testing"; then
    VALIDATION_REASON="the testing module is disabled"
    return 0
  fi

  local failures="" output rc
  local run_build=false run_test=false
  if [[ "$(cfg_get "testing.npm_build")" == "true" ]] && _has_npm_build_script; then run_build=true; fi
  if [[ "$(cfg_get "testing.npm_test")" == "true" ]] && _has_npm_test_script; then run_test=true; fi

  # 1. Node.js: install exactly what the lock file says, then build and test
  if [[ "$run_build" == "true" || "$run_test" == "true" ]]; then
    local install=(npm install --ignore-scripts)
    if [[ -f package-lock.json ]]; then install=(npm ci --ignore-scripts); fi
    rc=0
    output=$(_run_with_timeout 600 "${install[@]}" 2>&1) || rc=$?
    if (( rc != 0 )); then
      _check_failed "$report_as" "install_failed" "${install[0]} ${install[1]}" "$rc" "$output"
    else
      if [[ "$run_build" == "true" ]]; then
        rc=0
        output=$(_run_with_timeout 300 npm run build 2>&1) || rc=$?
        if (( rc == 0 )); then
          CHECKED_NODE=true
          _check_passed "$report_as" "build_passed" "npm run build"
        else
          _check_failed "$report_as" "build_failed" "npm run build" "$rc" "$output"
        fi
      fi
      if [[ "$run_test" == "true" ]]; then
        rc=0
        output=$(_run_with_timeout 300 npm test 2>&1) || rc=$?
        if (( rc == 0 )); then
          CHECKED_NODE=true
          _check_passed "$report_as" "test_passed" "npm test"
        else
          _check_failed "$report_as" "test_failed" "npm test" "$rc" "$output"
        fi
      fi
    fi
  fi

  # 2. Python: the repo's requirements go into a throwaway environment
  if [[ "$(cfg_get "testing.pytest")" == "true" ]] && _has_pytest_config_or_tests; then
    local venv
    venv="$(mktemp -d)/venv"
    rc=0
    output=$(
      python3 -m venv --system-site-packages "$venv" 2>&1 || exit 1
      if [[ -f requirements.txt ]]; then
        _run_with_timeout 600 "$venv/bin/python" -m pip install -q --disable-pip-version-check -r requirements.txt 2>&1 || exit 1
      fi
    ) || rc=$?
    if (( rc != 0 )); then
      _check_failed "$report_as" "pytest_failed" "installing Python requirements" "$rc" "$output"
    else
      output=$(_run_with_timeout 300 "$venv/bin/python" -m pytest --tb=short -q 2>&1) || rc=$?
      if (( rc == 0 )); then
        CHECKED_PYTHON=true
        _check_passed "$report_as" "pytest_passed" "pytest"
      elif (( rc == 5 )); then
        log_info "pytest found no tests"
      else
        _check_failed "$report_as" "pytest_failed" "pytest" "$rc" "$output"
      fi
    fi
    rm -rf "$(dirname "$venv")"
  fi

  if [[ -n "$failures" ]]; then
    VALIDATION_STATUS=failed
    VALIDATION_REASON="$failures"
  elif [[ "$CHECKED_NODE" == "true" || "$CHECKED_PYTHON" == "true" ]]; then
    VALIDATION_STATUS=passed
    VALIDATION_REASON="build and tests passed"
  fi
  return 0
}

_check_passed() {
  log_info "$3 passed"
  if [[ -n "$1" ]]; then log_summary "$1" "test-build" "$2" "$3 passed successfully"; fi
}

# Adds to $failures in run_checks and shows the end of the output.
_check_failed() {
  failures="${failures:+${failures}; }$3 failed with exit code $4"
  log_warn "$3 failed (exit code $4)"
  printf '%s\n' "$5" | tail -n 15 | sed 's/^/      | /'
  if [[ -n "$1" ]]; then log_summary "$1" "test-build" "$2" "$3 failed with exit code $4"; fi
}
