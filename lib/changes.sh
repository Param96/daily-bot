#!/usr/bin/env bash
# ------------------------------------------------------------------
# lib/changes.sh — how an automated change travels from tool to GitHub
#
# Analyze phase (third-party code, no token):
#   collect_change   save the files a tool modified, then reset the tree
#   validate_changes test the original code, then each change on its own
#
# Publish phase (write token, no third-party code):
#   publish_changes  turn tested changes into PRs or commits
# ------------------------------------------------------------------

# ---- Analyze phase ----

# Put the working clone back to the last commit. Analyze phase only: this
# deletes untracked files, which is safe solely in the bot's temporary clone.
reset_tree() {
  if [[ "${DAILYBOT_PHASE:-}" != "analyze" ]]; then
    log_error "reset_tree called outside the analyze phase"
    return 1
  fi
  git reset --hard -q && git clean -ffdxq || {
    log_error "Could not reset the working copy in $(basename "$PWD")"
    return 1
  }
}

# Save the tracked files a tool just modified as one change.
# Usage: collect_change "type" "details text" [pathspec...]
# Returns 0 if a change was saved, 1 if there was none, 2 on failure.
# Allowed file names per type are enforced again by lib/result.py on publish.
collect_change() {
  local kind="$1" details="$2"
  shift 2
  local folder="${STAGING_DIR}/changes/${kind}"
  local count=0 path

  while IFS= read -r -d '' path; do
    # CI settings and the bot's own config must be changed by a person.
    case "$path" in .github/*|.daily-bot.yml) continue ;; esac
    [[ -f "$path" && ! -L "$path" ]] || continue
    if ! mkdir -p "${folder}/files/$(dirname "$path")" || ! cp "$path" "${folder}/files/${path}"; then
      log_error "Could not save changed file ${path}"
      reset_tree || true
      return 2
    fi
    count=$((count + 1))
  done < <(git diff --name-only -z HEAD -- "$@")

  reset_tree || return 2
  if (( count == 0 )); then
    return 1
  fi
  printf '%s' "$details" > "${folder}/details"
  echo untested > "${folder}/validation"
  return 0
}

# Run the repo's own build and tests on the original code, then on each change
# separately. Every run uses its own copy, so nothing carries over.
validate_changes() {
  local repo_name="$1" repo_dir="$2"
  local baseline baseline_reason

  _validate_copy "$repo_dir" "baseline" "$repo_name"
  baseline="$VALIDATION_STATUS"
  baseline_reason="$VALIDATION_REASON"

  local folder kind
  for folder in "${STAGING_DIR}"/changes/*/; do
    [[ -d "$folder" ]] || continue
    kind=$(basename "$folder")
    if [[ "$baseline" == "failed" ]]; then
      VALIDATION_STATUS=failed
      VALIDATION_REASON="cannot be verified: checks already fail without this change (${baseline_reason})"
    else
      _validate_copy "$repo_dir" "$kind"
      if [[ "$VALIDATION_STATUS" == "failed" ]]; then
        send_webhook_critical "Automated change '${kind}' broke the build or tests of ${repo_name} and was rejected."
      fi
    fi
    echo "$VALIDATION_STATUS" > "${folder}/validation"
    echo "$VALIDATION_REASON" > "${folder}/reason"
    log_info "Change '${kind}' on ${repo_name}: ${VALIDATION_STATUS} (${VALIDATION_REASON})"
  done
}

# Sets VALIDATION_STATUS and VALIDATION_REASON.
_validate_copy() {
  local repo_dir="$1" kind="$2" report_as="${3:-}"
  local copy="${WORKDIR}/check-${kind}"
  local files_dir="${STAGING_DIR}/changes/${kind}/files"

  VALIDATION_STATUS=failed
  VALIDATION_REASON="could not prepare a test copy"
  if ! git -C "$repo_dir" worktree add -q --detach "$copy" HEAD; then
    log_error "Could not create a test copy for ${kind}"
    return 0
  fi
  if [[ "$kind" != "baseline" ]] && ! cp -R "${files_dir}/." "$copy/"; then
    log_error "Could not apply change ${kind} to its test copy"
    return 0
  fi

  local orig_dir="$PWD"
  cd "$copy" || return 0
  run_checks "$report_as"

  # A change only counts as tested if the matching kind of check really ran.
  if [[ "$kind" != "baseline" && "$VALIDATION_STATUS" == "passed" ]]; then
    local path needs_python=false needs_node=false
    while IFS= read -r -d '' path; do
      case "$path" in
        *.py|*requirements.txt) needs_python=true ;;
        *) needs_node=true ;;
      esac
    done < <(find "$files_dir" -type f -print0)
    if [[ "$needs_python" == "true" && "$CHECKED_PYTHON" != "true" ]]; then
      VALIDATION_STATUS=untested
      VALIDATION_REASON="no Python tests cover this change"
    elif [[ "$needs_node" == "true" && "$CHECKED_NODE" != "true" ]]; then
      VALIDATION_STATUS=untested
      VALIDATION_REASON="no npm build or test covers this change"
    fi
  fi
  cd "$orig_dir" || true
  git -C "$repo_dir" worktree remove --force "$copy" 2>/dev/null || rm -rf "$copy"
}

# ---- Publish phase ----

# Is this change type switched on, and does it go through a pull request?
# Decided from config read on this side, never from the analyze result.
# Prints: pr | direct | off
_change_mode() {
  case "$1" in
    lint-format)
      module_enabled "lint" || { echo off; return; }
      [[ "$(cfg_get "lint.pr_mode")" == "false" ]] && echo direct || echo pr ;;
    npm-audit-fix)
      module_enabled "security" && [[ "$(cfg_get "security.npm_audit")" != "false" ]] || { echo off; return; }
      [[ "$(cfg_get "security.npm_audit_pr_mode")" == "false" ]] && echo direct || echo pr ;;
    autoflake)
      module_enabled "quality" && [[ "$(cfg_get "quality.autoflake")" == "true" ]] || { echo off; return; }
      [[ "$(cfg_get "quality.autoflake_pr_mode")" == "false" ]] && echo direct || echo pr ;;
    deps-npm)
      module_enabled "dependencies" && [[ "$(cfg_get "dependencies.npm_update")" == "true" ]] && echo pr || echo off ;;
    deps-pip)
      module_enabled "dependencies" && [[ "$(cfg_get "dependencies.pip_update")" == "true" ]] && echo pr || echo off ;;
    *) echo off ;;
  esac
}

_change_title() {
  case "$1" in
    lint-format)   echo "fix: automated lint/format fixes" ;;
    npm-audit-fix) echo "fix: automated npm audit fixes" ;;
    autoflake)     echo "fix: remove unused imports and variables" ;;
    deps-npm)      echo "fix: update outdated npm dependencies" ;;
    deps-pip)      echo "fix: update outdated pip dependencies" ;;
  esac
}

# Publish every tested change in an unpacked result.
# Usage: publish_changes "repo" "unpacked result dir"   (cwd: fresh clone)
publish_changes() {
  local repo_name="$1" result="$2"
  [[ -d "${result}/changes" ]] || return 0

  if [[ "$(git rev-parse HEAD)" != "$(cat "${result}/base")" ]]; then
    log_warn "${repo_name} changed while it was being tested; its automated changes wait for the next run"
    log_summary "$repo_name" "changes" "postponed" "Repository changed during testing"
    return 0
  fi

  # Pull requests first: they start from the exact commit that was tested.
  # Then at most one direct commit, because a second one on top is untested.
  local pass kind mode direct_done=false
  for pass in pr direct; do
    for kind in lint-format npm-audit-fix autoflake deps-npm deps-pip; do
      [[ -d "${result}/changes/${kind}" ]] || continue
      mode=$(_change_mode "$kind")
      if [[ "$mode" == "off" && "$pass" == "pr" ]]; then
        log_warn "Ignoring '${kind}' for ${repo_name}: it is switched off"
      fi
      [[ "$mode" == "$pass" ]] || continue
      if [[ "$pass" == "direct" && "$direct_done" == "true" ]]; then
        log_info "'${kind}' on ${repo_name} waits for the next run, to be tested on top of this one"
        continue
      fi
      if _publish_change "$repo_name" "$kind" "$mode" "${result}/changes/${kind}" && [[ "$pass" == "direct" ]]; then
        direct_done=true
      fi
    done
  done
}

_publish_change() {
  local repo_name="$1" kind="$2" mode="$3" folder="$4"
  local status reason
  status=$(cat "${folder}/validation")
  reason=$(cat "${folder}/reason")

  # Fail closed: a change that was not proven to work is not published.
  if [[ "$status" == "untested" && "$(cfg_get "testing.require_tests")" == "false" ]]; then
    log_warn "'${kind}' on ${repo_name} is untested; allowed by testing.require_tests: false"
  elif [[ "$status" != "passed" ]]; then
    log_warn "Not publishing '${kind}' on ${repo_name}: ${status} (${reason})"
    log_summary "$repo_name" "changes" "not_published" "${kind}: ${status} (${reason})"
    return 1
  fi

  local paths=() path mode_bits
  while IFS= read -r path; do
    # Only existing regular files: no new files, links or submodules.
    mode_bits=$(git --literal-pathspecs ls-files -s -- "$path" | cut -d' ' -f1)
    if [[ "$mode_bits" != "100644" && "$mode_bits" != "100755" ]] || [[ -L "$path" ]]; then
      log_error "Rejected '${kind}' on ${repo_name}: ${path} is not an existing regular file"
      discard_changes ${paths[@]+"${paths[@]}"} || true
      return 1
    fi
    if ! cat "${folder}/files/${path}" > "$path"; then
      log_error "Could not apply '${kind}' to ${path} on ${repo_name}"
      discard_changes ${paths[@]+"${paths[@]}"} "$path" || true
      return 1
    fi
    paths+=("$path")
  done < "${folder}/paths"

  local title rc=0
  title=$(_change_title "$kind")
  if [[ "$mode" == "pr" ]]; then
    local body
    body=$(printf 'Automated change by daily-bot. Please review before merging.\n\n**Checks:** %s (%s)\n\n**Files:** %s\n\n```\n%s\n```\n' \
      "$status" "$reason" "${#paths[@]}" "$(cat "${folder}/details")")
    propose_as_pr "$repo_name" "$kind" "$title" "$body" "${paths[@]}" || rc=$?
  else
    commit_and_push "$title" "${paths[@]}" || rc=$?
  fi

  case "$rc" in
    0) log_summary "$repo_name" "changes" "published" "${kind}: ${title}" ;;
    1) log_info "'${kind}' on ${repo_name}: nothing to publish" ;;
    *) log_summary "$repo_name" "changes" "error" "${kind}: could not be published"
       discard_changes "${paths[@]}" || true ;;
  esac
  return "$rc"
}
