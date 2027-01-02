#!/usr/bin/env bash
# ------------------------------------------------------------------
# modules/rollback.sh — Rollback module for daily-bot (DISABLED)
#
# Automatic rollback is switched off until a safe version is built and
# tested. See rollback_commit in lib/utils.sh for why and what is needed.
# This module never changes a repository, even if a repo's .daily-bot.yml
# sets rollback.enabled to true.
#
# Entry point: run_rollback <repo_name> <repo_dir>
# ------------------------------------------------------------------

run_rollback() {
  local repo_name="$1"

  if module_enabled "rollback"; then
    log_warn "rollback.enabled is set for ${repo_name}, but automatic rollback is disabled in this version; nothing will be reverted"
  else
    log_info "Automatic rollback is disabled for ${repo_name}"
  fi
  return 0
}
