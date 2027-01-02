#!/usr/bin/env bash
# ------------------------------------------------------------------
# modules/docs.sh — Documentation auto-deploy module for daily-bot
#
#   run_docs          analyze phase: build the docs (runs repo code, no token)
#   run_docs_publish  publish phase: push the finished files to gh-pages
# ------------------------------------------------------------------

run_docs() {
  local repo_name="$1"
  local repo_dir="$2"

  if ! module_enabled "docs"; then
    return 0
  fi

  log_info "Building documentation for $repo_name..."

  local orig_pwd
  orig_pwd="$(pwd)"
  cd "$repo_dir" || return 1

  local build_dir=""

  # 1. Check for MkDocs
  if [[ -f "mkdocs.yml" ]]; then
    if command -v mkdocs &>/dev/null; then
      if mkdocs build; then
        build_dir="site"
      else
        log_error "Failed to build mkdocs for $repo_name"
        log_summary "$repo_name" "docs" "error" "mkdocs build failed"
      fi
    else
      log_warn "mkdocs.yml found but mkdocs command not installed"
    fi
  # 2. Check for docs/Makefile (Sphinx)
  elif [[ -f "docs/Makefile" ]]; then
    if command -v sphinx-build &>/dev/null || command -v make &>/dev/null; then
      if make -C docs html; then
        build_dir="docs/_build/html"
      else
        log_error "Failed to build sphinx docs for $repo_name"
        log_summary "$repo_name" "docs" "error" "sphinx make html failed"
      fi
    fi
  fi

  if [[ -n "$build_dir" ]]; then
    if [[ ! -d "$build_dir" ]]; then
      log_warn "Build directory $build_dir not found after successful build"
    elif ! cp -R "$build_dir" "${STAGING_DIR}/docs"; then
      log_error "Could not save built docs for $repo_name"
    fi
  fi

  reset_tree || true
  cd "$orig_pwd" || return 1
}

# Usage: run_docs_publish "repo" "unpacked result dir"   (cwd: fresh clone)
run_docs_publish() {
  local repo_name="$1" docs="$2/docs"

  [[ -d "$docs" ]] || return 0
  module_enabled "docs" || return 0
  [[ "$(cfg_get "docs.deploy_gh_pages")" == "true" ]] || return 0

  if [[ "$DRY_RUN" == "true" ]]; then
    log_info "[dry-run] would deploy docs of ${repo_name} to gh-pages"
    return 0
  fi

  # Build a commit from that folder alone, using a separate index.
  local commit_sha
  if ! commit_sha=$(
    set -e
    export GIT_DIR="$PWD/.git" GIT_INDEX_FILE="$PWD/.git/docs_index" GIT_WORK_TREE="$docs"
    cd "$docs"
    git add -A -f .
    tree=$(git write-tree)
    echo "Auto-deploy docs for $(date -u +'%Y-%m-%d')" \
      | git -c user.name="$GH_USER" -c user.email="${GH_USER}@users.noreply.github.com" commit-tree "$tree"
  ); then
    log_error "Could not prepare the docs commit for $repo_name"
    return 1
  fi

  if git push origin "${commit_sha}:refs/heads/gh-pages" --force; then
    log_summary "$repo_name" "docs" "success" "Deployed docs to gh-pages"
  else
    log_error "Failed to push gh-pages for $repo_name"
    log_summary "$repo_name" "docs" "error" "Failed to push gh-pages branch"
  fi
}
