"""Hand results from the analyze phase to the publish phase.

The analyze phase runs third-party code, so its output is UNTRUSTED. `unpack`
runs next to the GitHub write token and therefore accepts only what it expects:
known change types, allowed file names, limited sizes, plain text.

Standard library only. Always run with `python3 -I`.

  result.py pack   STAGING_DIR OUTPUT.json REPO BASE_SHA
  result.py unpack INPUT.json OUTPUT_DIR REPO
  result.py merge  SUMMARY_DIR OUTPUT.json
"""
import base64
import json
import os
import re
import sys

VERSION = 1
MAX_RESULT_BYTES = 200 * 1024 * 1024
MAX_FILE_BYTES = 20 * 1024 * 1024
MAX_FILES = 5000
MAX_ENTRIES = 5000
MAX_TEXT = 4000
MAX_DETAILS = 40000

NPM_FILES = {"package.json", "package-lock.json"}
CHANGE_TYPES = {
    "lint-format": lambda p: not is_sensitive(p),
    "npm-audit-fix": lambda p: p in NPM_FILES,
    "autoflake": lambda p: p.endswith(".py") and not is_sensitive(p),
    "deps-npm": lambda p: p in NPM_FILES,
    "deps-pip": lambda p: p == "requirements.txt",
}
VALIDATION = {"passed", "failed", "untested"}


class Rejected(Exception):
    """The result is malformed or contains something not allowed."""


def is_sensitive(path):
    """Files that control CI or the bot itself must be changed by a person."""
    return path.split("/")[0] == ".github" or path == ".daily-bot.yml"


def check_path(path):
    if not isinstance(path, str) or not path or len(path) > 1000:
        raise Rejected("invalid file path")
    if any(ord(c) < 32 or ord(c) == 127 for c in path) or "\\" in path:
        raise Rejected("file path contains control characters")
    parts = path.split("/")
    if any(part in ("", ".", "..") or part.lower() == ".git" for part in parts):
        raise Rejected(f"unsafe file path: {path!r}")
    return path


def clean(value, limit=MAX_TEXT):
    """One line of plain text, so it cannot forge log lines or report rows."""
    if not isinstance(value, str):
        raise Rejected("expected text")
    return "".join(c if c.isprintable() else " " for c in value)[:limit]


def read_text(path, default=""):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except FileNotFoundError:
        return default


def read_entries(summary_path):
    """Read a summary file plus the .ndjson file used when it was unwritable."""
    entries = []
    text = read_text(summary_path).strip()
    if text:
        entries.extend(json.loads(text))
    for line in read_text(summary_path + ".ndjson").splitlines():
        if line.strip():
            entries.append(json.loads(line))
    return entries


def read_tree(root):
    files = {}
    for folder, dirs, names in os.walk(root):
        dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(folder, d))]
        for name in names:
            full = os.path.join(folder, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            with open(full, "rb") as f:
                files[os.path.relpath(full, root)] = base64.b64encode(f.read()).decode()
    return files


def write_json(path, data):
    """Write to a temporary name first: readers never see half a file."""
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1)
    os.replace(tmp, path)


def pack(staging, output, repo, base):
    changes = []
    changes_dir = os.path.join(staging, "changes")
    for kind in sorted(os.listdir(changes_dir)) if os.path.isdir(changes_dir) else []:
        folder = os.path.join(changes_dir, kind)
        changes.append({
            "type": kind,
            "validation": read_text(os.path.join(folder, "validation"), "untested").strip(),
            "reason": read_text(os.path.join(folder, "reason")).strip()[:MAX_TEXT],
            "details": read_text(os.path.join(folder, "details"))[:MAX_DETAILS],
            "files": read_tree(os.path.join(folder, "files")),
        })
    sbom = read_text(os.path.join(staging, "sbom.json"))
    write_json(output, {
        "version": VERSION,
        "repo": repo,
        "base": base,
        "errors": read_text(os.path.join(staging, "failures.txt")).splitlines(),
        "summary": read_entries(os.path.join(staging, "summary.json")),
        "alerts": [json.loads(line) for line in read_text(os.path.join(staging, "alerts.ndjson")).splitlines()],
        "changes": changes,
        "sbom": json.loads(sbom) if sbom.strip() else None,
        "docs": read_tree(os.path.join(staging, "docs")),
    })


def write_files(files, root, allowed=lambda p: True):
    if not isinstance(files, dict) or len(files) > MAX_FILES:
        raise Rejected("invalid file list")
    for path, content in files.items():
        check_path(path)
        if not allowed(path):
            raise Rejected(f"file not allowed for this change: {path!r}")
        if not isinstance(content, str) or len(content) > MAX_FILE_BYTES * 4 // 3 + 4:
            raise Rejected(f"file too large: {path!r}")
        data = base64.b64decode(content, validate=True)
        target = os.path.join(root, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "xb") as f:
            f.write(data)


def unpack(source, output, repo):
    if os.path.islink(source) or os.path.getsize(source) > MAX_RESULT_BYTES:
        raise Rejected("result is a link or too large")
    with open(source, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict) or data.get("version") != VERSION:
        raise Rejected("unknown result format")
    if data.get("repo") != repo:
        raise Rejected("result belongs to a different repository")
    base = data.get("base")
    if not isinstance(base, str) or not re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", base):
        raise Rejected("invalid base commit")
    for key in ("errors", "summary", "alerts", "changes"):
        if not isinstance(data.get(key), list) or len(data[key]) > MAX_ENTRIES:
            raise Rejected(f"invalid {key}")

    os.makedirs(output)
    entries = []
    for entry in data["summary"]:
        if not isinstance(entry, dict):
            raise Rejected("invalid summary entry")
        row = {key: clean(entry.get(key, "")) for key in ("ts", "module", "action", "detail")}
        row["repo"] = repo  # a repository can only report about itself
        entries.append(row)
    write_json(os.path.join(output, "summary.json"), entries)

    seen = set()
    for change in data["changes"]:
        if not isinstance(change, dict) or change.get("type") not in CHANGE_TYPES:
            raise Rejected("unknown change type")
        kind = change["type"]
        if kind in seen or change.get("validation") not in VALIDATION or not change.get("files"):
            raise Rejected(f"invalid change: {kind}")
        seen.add(kind)
        folder = os.path.join(output, "changes", kind)
        write_files(change["files"], os.path.join(folder, "files"), CHANGE_TYPES[kind])
        details = change.get("details", "")
        if not isinstance(details, str):
            raise Rejected("invalid details")
        # Inside a code block, so it cannot add links, mentions or headings.
        details = "\n".join(clean(line) for line in details[:MAX_DETAILS].splitlines())
        texts = {
            "validation": change["validation"],
            "reason": clean(change.get("reason", "")),
            "details": details.replace("```", "'''"),
        }
        for name, text in texts.items():
            with open(os.path.join(folder, name), "w", encoding="utf-8") as f:
                f.write(text)
        with open(os.path.join(folder, "paths"), "w", encoding="utf-8") as f:
            f.writelines(path + "\n" for path in sorted(change["files"]))

    with open(os.path.join(output, "alerts.txt"), "w", encoding="utf-8") as f:
        f.writelines(clean(alert) + "\n" for alert in data["alerts"][:20])
    with open(os.path.join(output, "errors.txt"), "w", encoding="utf-8") as f:
        f.writelines(clean(error) + "\n" for error in data["errors"])
    with open(os.path.join(output, "base"), "w", encoding="utf-8") as f:
        f.write(base)
    if data.get("sbom") is not None:
        if not isinstance(data["sbom"], dict):
            raise Rejected("invalid SBOM")
        write_json(os.path.join(output, "sbom.json"), data["sbom"])
    if data.get("docs"):
        write_files(data["docs"], os.path.join(output, "docs"))


def merge(folder, output):
    entries = []
    for name in sorted(os.listdir(folder)):
        if name.endswith(".json"):
            entries.extend(read_entries(os.path.join(folder, name)))
    write_json(output, entries)


def main(argv):
    commands = {"pack": (pack, 4), "unpack": (unpack, 3), "merge": (merge, 2)}
    if len(argv) < 2 or argv[1] not in commands or len(argv) - 2 != commands[argv[1]][1]:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        commands[argv[1]][0](*argv[2:])
    except (Rejected, OSError, ValueError, TypeError, AttributeError, RecursionError) as exc:
        print(f"   [ERROR] result.py {argv[1]}: {type(exc).__name__}: {clean(str(exc), 300)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
