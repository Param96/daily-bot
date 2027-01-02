# daily-bot 🤖

Automated daily maintenance for all your GitHub repos. Runs as a GitHub Action — lints, audits, cleans up, safely applies auto-fixes, and reports.

## What It Does

| Module | Actions | Auto-fix? |
|--------|---------|-----------|
| **Lint & Format** | ESLint, Prettier, Black | ✅ PR Mode |
| **Security** | `npm audit`, `pip-audit`, `gitleaks`, `trivy`, `syft` (SBOM), Secret Rotation, license check | ✅ Partial |
| **Repo Hygiene** | Stale branches/issues, branch protection audit, orphan repo detector, README/links check | ✅ Partial |
| **Code Quality** | `autoflake`, `ts-prune`, `mypy`, `tsc`, `hadolint`, YAML lint, `depcheck`, `vulture`, `radon`, `jscpd` | ✅ Partial |
| **Dependencies** | Outdated NPM and PIP dependencies | ✅ PR Mode |
| **Test & Rollback**| Run `npm run build`/`npm test`/`pytest` on every change before it is published; auto-revert is currently disabled | N/A |
| **Reporting** | Daily summary, profile README update, SVG dashboard, `CHANGELOG.md` generation, tiered webhooks | N/A |

### 🛡️ Safety First
- **Dry-Run Mode**: See what would change before it happens.
- **Token Isolation**: Builds, tests and third-party tools run in a job that has no secrets. The job that has your token runs none of them.
- **Test Gates**: Each auto-fix is built and tested on its own first. If checks fail, or no test covers the change, no PR or commit is made (`testing.require_tests: false` allows untested changes).
- **Honest Status**: If a push, PR, report or analysis does not work, the GitHub Actions run fails and names the reason.
- **Verified Tools**: Actions are pinned to commits, and packages and binaries to checksums (see `tools/`).
- **Rollback**: Disabled until a safe version is built. The bot never reverts commits, whatever `rollback.enabled` says.
- **PR Mode**: Risky auto-fixes (like unused dependency removal or unused exports) are opened as PRs rather than directly committed.
- **Self-Healing**: Malformed `.daily-bot.yml` configs in your repos won't crash the bot; it alerts you and falls back to safe defaults.

## Setup

### 1. Fork or clone this repo

```bash
git clone https://github.com/Param96/daily-bot.git
```

### 2. Create a fine-grained Personal Access Token

Go to **Settings → Developer settings → Fine-grained tokens** and create a token with:

| Permission | Access |
|------------|--------|
| **Contents** | Read and write |
| **Issues** | Read and write |
| **Pull requests** | Read and write |
| **Administration** | Read and write |
| **Actions** | Read and write |
| **Commit statuses** | Read and write |

Set **Repository access** to "All repositories" (or select the ones you want maintained).

### 3. Add secrets to your repo

Go to **Settings → Secrets and variables → Actions** and add:

| Secret | Value |
|--------|-------|
| `PAT_TOKEN` | Your Personal Access Token |
| `WEBHOOK_URL` | *(Optional)* Discord or Slack webhook URL |

### 4. Configure exclusions

Edit `exclude.txt` to list repos you don't want touched (one per line):

```text
meadow-world
some-client-project
```

### 5. Run it

Start it via **Actions → Daily Repo Maintenance → Run workflow**. Set `dry_run` to `true` first, to see what would happen without changing anything.

The schedule is switched off for now. To run every two hours, restore the `schedule` lines shown in the workflow file.

### Troubleshooting authentication failures

If runs work for a while and then fail with `could not read Username` or `Bad credentials`, check the expiration and repository access of your personal access token. Replace **Settings → Secrets and variables → Actions → PAT_TOKEN** with a valid token when needed. Updating a token locally does not update the Actions secret. Fine-grained tokens must include every maintained repository and may require organization approval.

The `publish` job checks `PAT_TOKEN` before it changes anything; the other jobs never receive it. The built-in token cannot replace the personal access token for maintenance across your other repositories.

## How a Run Works

| Job | What it does | Secrets |
|-----|--------------|---------|
| `plan` | Lists your public, non-archived repos, minus `exclude.txt` | Built-in read-only token |
| `analyze` (one machine per repo) | Runs the tools, builds and tests; saves one result file | None |
| `publish` | Checks the results, then opens PRs, pushes and writes reports | `PAT_TOKEN`, `WEBHOOK_URL` |

### Updating pinned tools

- **Binaries**: change version, URL and SHA-256 in `tools/tools.lock`. Take the checksum from the project's release page.
- **Python**: edit `tools/requirements.in`, then run
  `uv pip compile tools/requirements.in --generate-hashes --python-version 3.12 --python-platform x86_64-manylinux_2_28 -o tools/requirements.txt`
- **Node**: edit `tools/package.json`, then run `npm install --package-lock-only --ignore-scripts` in `tools/`.

### Running the tests

```bash
bash tests/regressions.sh
bash tests/safety-regressions.sh
bash tests/phase2-regressions.sh   # needs Python with PyYAML and pytest
```

They run offline against temporary repositories.

## Per-Repo Configuration

Drop a `.daily-bot.yml` in any repo's root to customize which checks run. All modules default to "safe" mode (read-only/reporting enabled, direct-commits disabled unless specified).

```yaml
# Example excerpt of .daily-bot.yml
lint:
  enabled: true
  eslint: true

security:
  enabled: true
  npm_audit_pr_mode: true       # Open PR instead of direct-commit
  trivy: true                   # Trivy filesystem/Dockerfile scan
  sbom: false                   # Generate SBOM via syft
  secret_rotation: true         # Check secrets-manifest.yml
  max_secret_age_days: 90

hygiene:
  enabled: true
  branch_protection: true       # Audit branch protection rules
  orphaned_repos: true          # Flag inactive repos
  orphan_months: 6

quality:
  enabled: true
  autoflake_pr_mode: true       # Propose PR for unused python imports
  depcheck: false               # Unused npm deps (can be slow)
  vulture: false                # Dead python code (can be noisy)
  radon: false                  # Cyclomatic complexity
  jscpd: false                  # Code duplication

testing:
  enabled: true
  pytest: true                  # Run tests on every change
  require_tests: true           # Only publish changes that were tested

dependencies:
  enabled: false                # Open PRs for outdated dependencies

reporting:
  changelog: true               # Auto-generate CHANGELOG.md from conventional commits
  dashboard_svg: true           # Generate cross-repo SVG dashboard
```

If no `.daily-bot.yml` is present, the bot uses sensible defaults from `daily-bot.default.yml`.

## Project Structure

```text
daily-bot/
├── .github/workflows/
│   └── daily-maintenance.yml    # GitHub Actions workflow
├── modules/
│   ├── rollback.sh              # Auto-revert (disabled)
│   ├── lint-format.sh           # ESLint, Prettier, Black
│   ├── security.sh              # audits, gitleaks, trivy, syft, secret rotation
│   ├── code-quality.sh          # autoflake, mypy, depcheck, vulture, radon, jscpd
│   ├── test-build.sh            # Builds and tests each change before publishing
│   ├── dependency-update.sh     # Outdated npm/pip updates via PR
│   ├── repo-hygiene.sh          # Stale tracking, branch protection, orphans
│   └── reporting.sh             # CHANGELOG, dashboard, webhooks, digests
├── lib/
│   ├── utils.sh                 # Shared functions, tiered webhooks, config parsing
│   ├── changes.sh               # Saves, tests and publishes automated changes
│   ├── result.py                # Writes and strictly checks result files
│   └── install-tools.sh         # Downloads tools and verifies checksums
├── tools/                       # Pinned tool versions and checksums
├── tests/                       # Offline regression tests
├── reports/                     # Auto-generated daily/weekly reports + SVG dashboard
├── stats/
│   └── repo-stats.csv           # Historical repo stats for trend tracking
├── daily-maintenance.sh         # Main script: plan, analyze, publish
├── daily-bot.default.yml        # Default per-repo config
├── exclude.txt                  # Repos to skip
└── README.md
```

## Reports & Notifications

### Daily Summary & SVG Dashboard
After each run, a markdown report is generated in `reports/YYYY-MM-DD.md`. A cross-repo aesthetic health dashboard is also generated at `reports/dashboard.svg` showing a composite health score for all processed repositories.

### Profile README
The bot updates a stats section in your GitHub profile README (`github.com/Param96/Param96`) automatically.

### Tiered Webhooks
If `WEBHOOK_URL` is set, the bot routes notifications:
- **Critical Tier**: Exposed secrets, stale secrets, broken CI, or failed rollbacks trigger an *immediate* ping with 🚨.
- **Routine Tier**: Formatting changes and daily stats are batched and sent once at the end of the run.

## License

MIT
