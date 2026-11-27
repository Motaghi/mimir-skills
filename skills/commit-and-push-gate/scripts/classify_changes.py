#!/usr/bin/env python3
"""Classify the candidate files of a commit for safe-to-commit.

Usage:
  classify_changes.py --session-repo PATH [--content-scanner CMD]
      [--expect-digest HEX | --verify-commit HEX [--expect-message FILE]]
      -- CANDIDATE [CANDIDATE ...]

Run it from the root of the repository whose changes are about to be
committed. PATH (or the SESSION_REPO environment variable) is the directory
the agent session was opened in; it is required. When that directory belongs
to a different repository than the current one, the verdict is
"sibling_confirm". Candidates are file paths relative to the repository root,
given after "--". Only the candidates are classified; other changed paths are
listed for display and never affect the verdict.

The patch digest binds an approval to the content git will record for the
candidates. With --expect-digest the verdict is "changed_since_review" when
the digest no longer matches. With --verify-commit the helper checks the
commit just made instead of the working tree.

Without --content-scanner the checks are file-name heuristics only, not a
secret scanner.

Exit codes: 0 on success (even if the verdict is blocked or needs
confirmation), 1 on an error and on a commit check that does not match,
2 on bad usage.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

PROG = "classify_changes.py"
USAGE = (
    "usage: classify_changes.py --session-repo PATH [--content-scanner CMD] "
    "[--expect-digest HEX | --verify-commit HEX [--expect-message FILE]] "
    "-- CANDIDATE [CANDIDATE ...]"
)

# Filename patterns that block a commit, each with the reason reported for it.
# The blocker is on intent, not extension only: "credentials.json" blocks,
# "credentials_test.json" also blocks, because the substring is the canonical
# signal.
BLOCK_PATTERNS = [
    (re.compile(r"(^|/)\.env(\..*)?$"), "name matches .env"),
    (re.compile(r"credentials", re.IGNORECASE), "name contains credentials"),
    (re.compile(r"secret", re.IGNORECASE), "name contains secret"),
    (re.compile(r"(^|/)id_rsa(\.pub)?$"), "name matches id_rsa"),
    (re.compile(r"(^|/)id_ed25519(\.pub)?$"), "name matches id_ed25519"),
    (re.compile(r"(^|/)id_ecdsa(\.pub)?$"), "name matches id_ecdsa"),
    (re.compile(r"\.pem$"), "name matches *.pem"),
    (re.compile(r"\.key$"), "name matches *.key"),
    (re.compile(r"\.p12$"), "name matches *.p12"),
    (re.compile(r"\.pfx$"), "name matches *.pfx"),
]

# Patterns that get a softer "token" warning. The user may still want
# to commit (e.g., a public OAuth token in a doc), so this is a warning
# not a hard block.
TOKEN_WARN_PATTERN = re.compile(r"token", re.IGNORECASE)

MAX_FILE_SIZE_BYTES = 10 * 1000 * 1000  # 10 MB (megabytes)

SCANNER_TIMEOUT_SECONDS = 10
HEURISTICS_NOTICE = "file-name heuristics only, not a secret scanner"
FILE_MODES = ("100644", "100755", "120000")
CONFLICT_REASON = "unresolved merge conflicts remain; resolve and stage them first"


class ClassifyError(Exception):
    """An error that ends the run with tree_status "error" and exit 1."""


class UsageError(Exception):
    """Bad usage: message to stderr, nothing on stdout, exit 2."""


def run_git(args: list[str], *, input_bytes: bytes | None = None) -> str:
    """Run git with the given args, return stdout. Raise on error."""
    try:
        result = subprocess.run(
            ["git", *args],
            input=input_bytes,
            capture_output=True,
            check=False,
        )
    except OSError as e:
        raise ClassifyError(f"git could not start: {e}") from e
    if result.returncode != 0:
        stderr = result.stderr.decode("utf-8", "replace").strip()
        raise ClassifyError(f"git {' '.join(args)} failed: {stderr}")
    return result.stdout.decode("utf-8", "surrogateescape")


def parse_args(argv: list[str]) -> dict:
    options = {
        "session_repo": None,
        "content_scanner": None,
        "expect_digest": None,
        "verify_commit": None,
        "expect_message": None,
    }
    names = {
        "--session-repo": "session_repo",
        "--content-scanner": "content_scanner",
        "--expect-digest": "expect_digest",
        "--verify-commit": "verify_commit",
        "--expect-message": "expect_message",
    }
    candidates: list[str] = []
    seen_separator = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            seen_separator = True
            candidates = argv[i + 1:]
            break
        name, has_value, value = arg.partition("=")
        if name in names:
            if not has_value:
                if i + 1 >= len(argv):
                    raise UsageError(f"{name} needs a value")
                value = argv[i + 1]
                i += 1
            options[names[name]] = value
            i += 1
            continue
        raise UsageError(f"unknown argument {arg}")

    if options["verify_commit"] is not None and options["expect_digest"] is not None:
        raise UsageError("--expect-digest and --verify-commit cannot be used together")
    if options["expect_message"] is not None and options["verify_commit"] is None:
        raise UsageError("--expect-message needs --verify-commit")
    if options["content_scanner"] is not None:
        try:
            words = shlex.split(options["content_scanner"])
        except ValueError as e:
            raise UsageError(f"--content-scanner cannot be split into words: {e}") from e
        if not words:
            raise UsageError("--content-scanner is empty")
        options["scanner_words"] = words
    if not options["session_repo"]:
        options["session_repo"] = os.environ.get("SESSION_REPO") or None
    if not options["session_repo"]:
        raise UsageError("--session-repo is required")
    if not seen_separator or not candidates:
        raise UsageError("give the candidate paths after --")
    options["candidates"] = candidates
    return options


def strip_newline(text: str) -> str:
    """Remove only the line terminator git adds to a path it prints."""
    return text[:-1] if text.endswith("\n") else text


# Variables that choose a repository, its index or its objects instead of the
# directory git is run in, and per-call settings, which can move the working tree.
REPOSITORY_SELECTION_VARIABLES = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
)


def discovery_environment() -> dict:
    """The environment without repository-selection variables, so git finds the
    repository from the directory it is given, as a fresh shell there would."""
    return {k: v for k, v in os.environ.items()
            if k not in REPOSITORY_SELECTION_VARIABLES
            and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))}


def rev_parse_path(directory: str, flag: str, env: dict) -> Path | None:
    """One path that `git rev-parse` prints for directory, or None."""
    try:
        result = subprocess.run(
            ["git", "-C", directory, "rev-parse", flag],
            capture_output=True,
            check=False,
            env=env,
        )
    except OSError:
        return None
    path = strip_newline(os.fsdecode(result.stdout))
    if result.returncode != 0 or not path:
        return None
    return Path(path).resolve()


def toplevel_at(directory: str) -> Path | None:
    """The top-level directory of the repository that holds directory, or None.

    The repository is found from directory itself: an inherited GIT_DIR or
    GIT_WORK_TREE never makes another repository answer for it.
    """
    return rev_parse_path(directory, "--show-toplevel", discovery_environment())


def require_environment_matches(cwd: str, root: Path) -> None:
    """The git calls of this run, and the commit after it, use the inherited
    environment; it must select the same repository as the current directory."""
    env = dict(os.environ)
    clean = discovery_environment()
    if (rev_parse_path(cwd, "--show-toplevel", env) != root
            or rev_parse_path(cwd, "--absolute-git-dir", env)
            != rev_parse_path(cwd, "--absolute-git-dir", clean)):
        raise ClassifyError(
            "the environment selects another repository than the current directory's "
            "(GIT_DIR, GIT_WORK_TREE, GIT_COMMON_DIR or a per-call setting), so git would "
            f"not commit in {root}; unset those variables or run from that repository's root"
        )


def require_root_cwd(root: Path) -> None:
    """The classifier runs from the repository root, because candidates are root-relative."""
    prefix = strip_newline(run_git(["rev-parse", "--show-prefix"]))
    if prefix or Path(os.getcwd()).resolve() != root:
        raise ClassifyError(
            f"run from the repository root ({root}); the current directory is {os.getcwd()}"
        )


def head_commit() -> str | None:
    probe = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", "HEAD^{commit}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if probe.returncode == 0 and probe.stdout.strip():
        return probe.stdout.strip()
    return None


def tree_entries(treeish: str | None, paths: list[str]) -> dict[str, tuple[str, str]]:
    """Exact-path entries of a tree: path -> (mode, object id).

    Paths are queried one depth at a time, because a path that is a prefix of
    another changes what ls-tree prints for both.
    """
    entries: dict[str, tuple[str, str]] = {}
    if not treeish:
        return entries
    by_depth: dict[int, list[str]] = {}
    for path in paths:
        by_depth.setdefault(path.count("/"), []).append(path)
    for group in by_depth.values():
        out = run_git(["--literal-pathspecs", "ls-tree", "-z", "--full-tree", treeish, "--", *group])
        for record in out.split("\x00"):
            if not record:
                continue
            meta, _, path = record.partition("\t")
            mode, _kind, oid = meta.split(" ")
            if path in group:
                entries[path] = (mode, oid)
    return entries


def index_records(paths: list[str]) -> list[tuple[str, str, int]]:
    """Index records matched by the paths: (path, mode, stage), every stage kept.

    A path that is a directory in the index matches its descendants, which
    are returned under their own paths.
    """
    out = run_git(["--literal-pathspecs", "ls-files", "-s", "-z", "--", *paths])
    records: list[tuple[str, str, int]] = []
    for record in out.split("\x00"):
        if not record:
            continue
        meta, _, path = record.partition("\t")
        mode, _oid, stage = meta.split(" ")
        records.append((path, mode, int(stage)))
    return records


def refuse_skip_worktree(candidates: list[str]) -> None:
    """A candidate git marks skip-worktree, as a sparse checkout does, is refused.

    git add refuses such a path, and git takes its working-tree copy to match the
    index, so a commit by that path records the index version: never a deletion
    of a missing file, nor the bytes on disk.
    """
    out = run_git(["--literal-pathspecs", "ls-files", "-t", "-z", "--", *candidates])
    for record in out.split("\x00"):
        tag, _, path = record.partition(" ")
        if tag == "S" and path in candidates:
            raise ClassifyError(
                f"{path}: git marks it skip-worktree (sparse checkout), so git add refuses it and "
                "a commit by this path would record the index version, not the file on disk; "
                "leave it out, or bring it back into the checkout first"
            )


def ancestors(path: str) -> list[str]:
    parts = path.split("/")
    return ["/".join(parts[:i]) for i in range(1, len(parts))]


def within(path: str, root: str) -> bool:
    return path == root or path.startswith(root + os.sep)


def normalise_candidates(raw: list[str], root: Path) -> list[str]:
    """Check each operand as given, then return its normalised spelling.

    The operand must resolve, through the file system, to the same place as
    its normalised spelling, inside the repository root.
    """
    real_root = os.path.realpath(root)
    candidates: list[str] = []
    for path in raw:
        if not path or os.path.isabs(path):
            raise ClassifyError(
                f"{path!r}: not a single file (give a path relative to the repository root)"
            )
        norm = os.path.normpath(path)
        if norm in (os.curdir, os.pardir) or norm.startswith(os.pardir + os.sep):
            raise ClassifyError(f"{path}: not a single file (it resolves outside the repository root)")
        parts = path.split("/")
        for i, part in enumerate(parts):
            # Look up the prefix through '..' itself, so a component that is not a
            # directory, or one that cannot be searched, refuses the operand.
            if part == os.pardir and not os.path.isdir(os.path.join(real_root, *parts[:i + 1])):
                raise ClassifyError(
                    f"{path}: not a single file (a component before '..' is not a directory it can pass through)"
                )
        given_parent = os.path.realpath(os.path.join(real_root, os.path.dirname(path) or os.curdir))
        if not within(given_parent, real_root):
            raise ClassifyError(f"{path}: not a single file (it resolves outside the repository root)")
        if given_parent != os.path.normpath(os.path.join(real_root, os.path.dirname(norm))):
            raise ClassifyError(
                f"{path}: not a single file (a directory on its path is a symbolic link or leaves the root)"
            )
        full = os.path.join(real_root, norm)
        if os.path.islink(full) and not within(os.path.realpath(full), real_root):
            raise ClassifyError(
                f"{path}: not a single file (a symbolic link whose target resolves outside the repository root)"
            )
        if norm not in candidates:
            candidates.append(norm)
    return candidates


def check_spelling(candidates: list[str]) -> None:
    """Verify mode: the operand spelling only, since the working tree may have moved on."""
    for path in candidates:
        if not path or os.path.isabs(path):
            raise ClassifyError(
                f"{path!r}: not a single file (give a path relative to the repository root)"
            )
        norm = os.path.normpath(path)
        if norm in (os.curdir, os.pardir) or norm.startswith(os.pardir + os.sep):
            raise ClassifyError(f"{path}: not a single file (it resolves outside the repository root)")


def check_candidates(candidates: list[str], root: Path, head: str | None,
                     records: list[tuple[str, str, int]]) -> None:
    """Each candidate must be one file git can stage by that exact path."""
    real_root = os.path.realpath(root)
    tracked_head = tree_entries(head, candidates)
    head_ancestors = tree_entries(head, sorted({a for p in candidates for a in ancestors(p)}))
    for path in candidates:
        full = os.path.join(real_root, path)
        index_modes = {mode for p, mode, _stage in records if p == path}
        head_mode = tracked_head.get(path, ("",))[0]
        problem = None
        blocking = [a for a in ancestors(path)
                    if head_ancestors.get(a, ("040000",))[0] != "040000"
                    or any(p == a for p, _mode, _stage in records)]
        if blocking:
            problem = f"git tracks {blocking[0]} as a file or submodule, and this path would replace it"
        elif "160000" in index_modes or head_mode == "160000":
            problem = "it is a submodule"
        elif head_mode == "040000" or any(p.startswith(path + "/") for p, _mode, _stage in records):
            problem = "git tracks it as a directory, and a pathspec for it would match the files under it"
        elif os.path.islink(full):
            if os.path.isdir(full):
                problem = "it is a symbolic link to a directory"
        elif os.path.isdir(full):
            problem = "it is a directory, and a directory pathspec would commit everything under it"
        elif os.path.lexists(full):
            if not os.path.isfile(full):
                problem = "it is not a regular file"
        elif not head_mode and not index_modes:
            problem = "it does not exist and git does not track it"
        elif head_mode not in FILE_MODES and not (index_modes & set(FILE_MODES)):
            problem = "it does not exist and git tracks it as something other than a file"
        if problem:
            raise ClassifyError(f"{path}: not a single file ({problem})")


def commit_type_changes(candidates: list[str], trees: list[dict[str, tuple[str, str]]]) -> list[str]:
    """Verify mode: candidates that HEAD or its parent holds as something other than a file."""
    changed: list[str] = []
    for path in candidates:
        for entries in trees:
            mode = entries.get(path, ("",))[0]
            if mode and mode not in FILE_MODES and path not in changed:
                changed.append(path)
    return changed


def status_paths() -> list[str]:
    """Every path `git status` reports, for the "not part of this commit" list.

    Parses `git status --porcelain=v2 -z --untracked-files=all --no-renames`,
    so a rename shows as a deletion plus an addition.
    """
    out = run_git(["status", "--porcelain=v2", "-z", "--untracked-files=all", "--no-renames"])
    paths: list[str] = []
    for record in out.split("\x00"):
        if not record:
            continue
        kind = record[0]
        if kind == "u":
            # `u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>`
            paths.append(record.split(" ", 10)[10])
        elif kind == "1":
            # `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>`
            paths.append(record.split(" ", 8)[8])
        elif kind == "2":
            # Not produced with --no-renames; kept for safety.
            paths.append(record.split(" ", 9)[9])
        elif kind == "?":
            paths.append(record[2:])
    return paths


def unmerged_paths(records: list[tuple[str, str, int]]) -> set[str]:
    return {p for p, _mode, stage in records if stage != 0}


def detect_blocks(paths: list[str], root: Path) -> tuple[list[str], dict[str, str], list[str]]:
    """Return (blocked, block_reasons, warnings) for the candidates."""
    blocked: list[str] = []
    reasons: dict[str, str] = {}
    warnings: list[str] = []
    for p in paths:
        full = root / p
        for pattern, reason in BLOCK_PATTERNS:
            if pattern.search(p):
                blocked.append(p)
                reasons[p] = reason
                break
        else:
            if full.is_file() and not full.is_symlink():
                try:
                    if full.stat().st_size > MAX_FILE_SIZE_BYTES:
                        blocked.append(p)
                        reasons[p] = "over 10 MB"
                        continue
                except OSError:
                    pass
            if TOKEN_WARN_PATTERN.search(p):
                warnings.append(f"{p} (filename contains 'token')")
    return blocked, reasons, warnings


def ignored_candidates(paths: list[str]) -> list[str]:
    """Return candidates that match .gitignore.

    Uses `git check-ignore` per file. Empty list if all clear.
    """
    flagged: list[str] = []
    for p in paths:
        result = subprocess.run(
            # check-ignore takes no literal-pathspec magic; a "./" prefix keeps a
            # leading ":" from being read as pathspec magic.
            ["git", "check-ignore", "--no-index", "--", "./" + p],
            capture_output=True,
            text=True,
            check=False,
        )
        # check-ignore exits 0 if the path is ignored, 1 if it is not.
        # Anything else is a real failure and must not pass silently.
        if result.returncode == 0:
            flagged.append(p)
        elif result.returncode != 1:
            raise ClassifyError(
                f"git check-ignore failed (exit {result.returncode}) for {p}: {result.stderr.strip()}"
            )
    return flagged


def run_content_scanner(words: list[str], paths: list[str], root: Path) -> list[str]:
    """Run the scanner once per file. Return the paths it reported."""
    findings: list[str] = []
    for p in paths:
        full = str(root / p)
        try:
            proc = subprocess.Popen(
                [*words, full],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as e:
            raise ClassifyError(f"content scanner could not start for {p}: {e}") from e
        try:
            code = proc.wait(timeout=SCANNER_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                proc.kill()
            proc.wait()
            raise ClassifyError(
                f"content scanner timed out after {SCANNER_TIMEOUT_SECONDS} seconds on {p}"
            )
        if code == 1:
            findings.append(p)
        elif code != 0:
            raise ClassifyError(f"content scanner failed (exit {code}) on {p}")
    return findings


def git_bool(name: str, default: bool) -> bool:
    result = subprocess.run(
        ["git", "config", "--type=bool", name],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        return default
    return result.stdout.strip() == "true"


def git_mode(full: Path, head_mode: str | None, settings: dict) -> str:
    """The mode the skill's commit records for the file at full.

    The skill commits with exact paths (`git commit -- <paths>`), which builds
    the commit from HEAD plus the working-tree files. Where git cannot read a
    mode from the file system, it keeps the mode of the HEAD entry, whatever
    the index holds; a path that HEAD lacks gets a plain file mode.
    """
    if full.is_symlink():
        return "120000"
    if head_mode == "120000" and not settings["symlinks"]:
        # With core.symlinks=false git checks a link out as a plain file holding
        # the target text and keeps recording it as a link.
        return "120000"
    if not settings["file_mode"]:
        return head_mode if head_mode in ("100644", "100755") else "100644"
    return "100755" if full.stat().st_mode & 0o100 else "100644"


def blob_id(full: Path, path: str) -> str:
    if full.is_symlink():
        data = os.fsencode(os.readlink(str(full)))
        return run_git(["hash-object", "--stdin"], input_bytes=data).strip()
    return run_git(["hash-object", "--", path]).strip()


def digest_of(base: str, entries: dict[str, str | None]) -> str:
    """SHA-256 (Secure Hash Algorithm 256) hash of the base id and each candidate's mode and blob id."""
    data = base.encode("utf-8") + b"\n"
    for path in sorted(entries, key=os.fsencode):
        value = entries[path]
        data += os.fsencode(path) + b"\x00"
        data += (value if value is not None else "deleted").encode("utf-8") + b"\n"
    return hashlib.sha256(data).hexdigest()


def prospective_entries(candidates: list[str], root: Path, head: str | None) -> dict[str, str | None]:
    """What the commit would record for each candidate: "mode blob", or None when absent."""
    recorded = tree_entries(head, candidates)
    settings = {"symlinks": git_bool("core.symlinks", True), "file_mode": git_bool("core.fileMode", True)}
    entries: dict[str, str | None] = {}
    for path in candidates:
        full = root / path
        if not os.path.lexists(str(full)):
            entries[path] = None
            continue
        mode = git_mode(full, recorded.get(path, (None,))[0], settings)
        entries[path] = f"{mode} {blob_id(full, path)}"
    return entries


def head_entries(head: str | None, candidates: list[str]) -> dict[str, str | None]:
    recorded = tree_entries(head, candidates)
    return {p: (f"{recorded[p][0]} {recorded[p][1]}" if p in recorded else None) for p in candidates}


STAT_DIFF_TIMEOUT_SECONDS = 10


def content_lines(data: bytes) -> list[bytes] | None:
    """Lines of text content with their endings, or None for binary content.

    Content is binary when a zero byte appears near the start, as git decides.
    Line endings are kept, so a change to the final newline alone still counts.
    """
    if b"\x00" in data[:8000]:
        return None
    return data.splitlines(keepends=True)


def count_lines(n: int) -> str:
    return f"{n} line{'' if n == 1 else 's'}"


class StoredContent:
    """The bytes git would store for a working-tree file, its clean filters applied.

    Blobs are written to a private temporary object directory with no link to
    the repository's objects, so the repository's object store is never written
    to or touched. A killed process can leave that temporary folder behind,
    holding compressed copies of the candidates.
    """

    def __init__(self) -> None:
        self.tmp: tempfile.TemporaryDirectory | None = None
        self.env: dict | None = None
        self.diff_env: dict | None = None

    def __enter__(self) -> "StoredContent":
        return self

    def __exit__(self, *exc) -> None:
        if self.tmp is not None:
            self.tmp.cleanup()

    def _environment(self) -> dict:
        if self.env is None:
            self.tmp = tempfile.TemporaryDirectory(prefix="classify-objects-")
            objects = os.path.join(self.tmp.name, "objects")
            os.mkdir(objects)
            self.env = dict(os.environ)
            self.env["GIT_OBJECT_DIRECTORY"] = objects
            self.env.pop("GIT_ALTERNATE_OBJECT_DIRECTORIES", None)
        return self.env

    def read(self, path: str, approved: str) -> bytes:
        """The stored bytes of path, only when they are the approved blob."""
        env = self._environment()
        oid: str | None = None
        failure = ""
        try:
            hashed = subprocess.run(
                ["git", "hash-object", "-w", "--", path], capture_output=True, check=False, env=env
            )
            if hashed.returncode == 0:
                oid = hashed.stdout.strip().decode("ascii")
            else:
                failure = (
                    f"git hash-object exited {hashed.returncode}: "
                    f"{hashed.stderr.decode('utf-8', 'replace').strip()}"
                )
        except (OSError, UnicodeDecodeError) as e:
            failure = str(e)
        if oid != approved:
            raise self._mismatch(path, oid, approved, failure)
        try:
            # Replace refs of the repository stay visible here, so they are turned
            # off: the bytes read must be the approved blob's own.
            return subprocess.run(
                ["git", "--no-replace-objects", "cat-file", "blob", approved],
                capture_output=True, check=True, env=env,
            ).stdout
        except (subprocess.CalledProcessError, OSError) as e:
            raise ClassifyError(could_not_read(path, approved, str(e))) from e

    @staticmethod
    def _mismatch(path: str, oid: str | None, approved: str, failure: str) -> ClassifyError:
        """The error that says why the isolated read did not give the approved blob.

        It is returned, never raised here; the caller raises it. The isolated read
        either failed (oid is None, failure says how) or gave another blob.
        """
        if not os.path.lexists(path):
            return ClassifyError(deleted_during_run(path, approved))
        # Hash again where the digest was taken, without writing.
        try:
            in_repo: str | None = run_git(["hash-object", "--", path]).strip()
        except ClassifyError:
            in_repo = None
            if not os.path.lexists(path):
                return ClassifyError(deleted_during_run(path, approved))
        if in_repo == approved:
            if oid is None:
                # The content is the approved one; only the isolated read failed.
                hint = ", and its clean filter may need the repository" if has_clean_filter(path) else ""
                return ClassifyError(
                    f"{path}: the diff stat could not read the approved blob {approved} in its own "
                    f"object directory ({failure}); the file still hashes to that blob in the "
                    f"repository{hint}, so the content is the approved one but no stat can be shown for it"
                )
            if not has_clean_filter(path):
                # No filter to blame: the file may have changed and come back between the reads.
                return ClassifyError(
                    f"{path}: inconsistent reads: the diff stat read blob {oid} in its own object "
                    f"directory, then the file hashed to the approved blob {approved} in the repository; "
                    "the cause is not known, so this file cannot be classified; run the classifier again"
                )
            # The same blob there, and a clean filter is set: it may need the repository.
            return ClassifyError(
                f"{path}: a clean filter reads the repository, so the diff stat cannot be "
                "computed apart from the repository and this file cannot be classified"
            )
        if oid is not None or in_repo is not None:
            return ClassifyError(changed_during_run(path, oid or in_repo, approved))
        return ClassifyError(could_not_read(path, approved, failure))

    def store(self, data: bytes) -> str:
        """Write data as a blob, as is, to the private object directory; return its id."""
        try:
            return subprocess.run(
                ["git", "hash-object", "-w", "--no-filters", "--stdin"],
                input=data, capture_output=True, check=True, env=self._environment(),
            ).stdout.strip().decode("ascii")
        except (subprocess.CalledProcessError, OSError, UnicodeDecodeError) as e:
            raise ClassifyError(f"the diff stat could not write a blob to its own object directory ({e})") from e

    def _diff_environment(self) -> dict:
        """A throwaway bare git directory beside the private objects, for the diff.

        It has no worktree, attributes or configuration of the repository's, and
        reads no global or system configuration, so no attribute or diff setting
        there or in the user's configuration can change the count. It is made
        with no template, so a template directory cannot give it configuration
        or attribute files either.
        """
        if self.diff_env is None:
            env = self._environment()
            git_dir = os.path.join(self.tmp.name, "diff.git")
            fmt = run_git(["rev-parse", "--show-object-format"]).strip() or "sha1"
            clean = {k: v for k, v in os.environ.items()
                     if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
                                  "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                                  "XDG_CONFIG_HOME", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
                                  "GIT_TEMPLATE_DIR")
                     and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))}
            # No global, system or per-call configuration either, so no user setting can
            # change the count.
            clean.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, HOME=self.tmp.name)
            subprocess.run(
                # An empty --template copies no template files at all.
                ["git", "init", "--bare", "-q", "--template=", f"--object-format={fmt}", git_dir],
                capture_output=True, check=True, env=clean, cwd=self.tmp.name,
            )
            self.diff_env = dict(clean, GIT_DIR=git_dir, GIT_ATTR_NOSYSTEM="1",
                                 GIT_OBJECT_DIRECTORY=env["GIT_OBJECT_DIRECTORY"])
        return self.diff_env

    def line_counts(self, old_oid: str, new_oid: str) -> tuple[int, int] | None:
        """Lines added and removed between two stored blobs, by git's own diff.

        Binary content never gets here. The diff runs in its own bare git
        directory with no attribute files, so a diff attribute or setting in the
        repository cannot hide or change the counts. None when git fails or takes
        longer than the time limit, so the work stays bounded.
        """
        try:
            result = subprocess.run(
                ["git", "-c", "core.attributesFile=/dev/null", "diff", "--numstat", "--text",
                 "--no-ext-diff", "--no-textconv", old_oid, new_oid],
                capture_output=True, check=False, env=self._diff_environment(),
                cwd=self.tmp.name, timeout=STAT_DIFF_TIMEOUT_SECONDS,
            )
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError, OSError, ClassifyError):
            return None
        fields = result.stdout.decode("utf-8", "replace").split("\t")
        if result.returncode != 0 or len(fields) < 2 or not (fields[0].isdigit() and fields[1].isdigit()):
            return None
        return int(fields[0]), int(fields[1])


def changed_during_run(path: str, got: str, approved: str) -> str:
    return (
        f"{path}: the file changed during the run (the diff stat read blob {got}, "
        f"not the approved blob {approved}); run the classifier again"
    )


def deleted_during_run(path: str, approved: str) -> str:
    return (
        f"{path}: the file was deleted during the run, after the digest read the approved blob "
        f"{approved}; run the classifier again"
    )


def has_clean_filter(path: str) -> bool:
    """Whether git's attributes name a filter driver for path; False when that cannot be read."""
    try:
        fields = run_git(["check-attr", "-z", "filter", "--", path]).split("\x00")
    except ClassifyError:
        return False
    return len(fields) >= 3 and fields[2] not in ("unspecified", "unset", "set")


def could_not_read(path: str, approved: str, detail: str) -> str:
    return (
        f"{path}: the diff stat could not read the approved blob {approved} "
        f"in its own object directory ({detail}); no stat is shown for content that was not approved"
    )


def diff_stat_of(changed: list[str], before: dict[str, str | None],
                 after: dict[str, str | None], root: Path) -> str:
    """One line per changed candidate, from the same entries and bytes the digest uses."""
    lines: list[str] = []
    with StoredContent() as stored:
        for path in changed:
            old, new = before[path], after[path]
            old_data = b""
            if old is not None:
                # Without replace refs, so the bytes are those of the blob id in HEAD.
                old_data = subprocess.run(
                    ["git", "--no-replace-objects", "cat-file", "blob", old.split(" ")[1]],
                    capture_output=True, check=True,
                ).stdout
            new_data = b""
            if new is not None:
                full = root / path
                approved = new.split(" ")[1]
                if full.is_symlink():
                    new_data = os.fsencode(os.readlink(str(full)))
                    got = stored.store(new_data)
                    if got != approved:
                        raise ClassifyError(changed_during_run(path, got, approved))
                else:
                    new_data = stored.read(path, approved)
            old_lines, new_lines = content_lines(old_data), content_lines(new_data)
            if old is None and new is None:
                text = "unchanged content, index state differs"
            elif old is None:
                text = "new file, " + ("binary" if new_lines is None else count_lines(len(new_lines)))
            elif new is None:
                text = "deleted, " + ("binary" if old_lines is None else count_lines(len(old_lines)))
            elif old_lines is None or new_lines is None:
                text = f"binary, {len(old_data)} -> {len(new_data)} bytes"
            elif old.split(" ")[1] == new.split(" ")[1]:
                text = f"mode {old.split(' ')[0]} -> {new.split(' ')[0]}"
            elif (counted := stored.line_counts(stored.store(old_data), new.split(" ")[1])) is None:
                text = (
                    f"changed, lines not counted: {len(old_lines)} -> {len(new_lines)} lines, "
                    f"{len(old_data)} -> {len(new_data)} bytes"
                )
            else:
                added, removed = counted
                text = f"+{added} -{removed}"
                if old.split(" ")[0] != new.split(" ")[0]:
                    text += f", mode {old.split(' ')[0]} -> {new.split(' ')[0]}"
            lines.append(f" {path} | {text}")
    if lines:
        lines.append(f" {len(lines)} file{'' if len(lines) == 1 else 's'} changed")
    return "\n".join(lines)


def sample_commit_messages(n: int = 10) -> list[str]:
    """Sample the last N commit subjects. Empty list if no history."""
    try:
        out = run_git(["log", "-n", str(n), "--format=%s"])
    except ClassifyError:
        return []
    return [line for line in out.splitlines() if line.strip()]


def propose_message(samples: list[str], paths: list[str], diff_stat: str) -> str:
    """Generate a placeholder commit message that matches sampled style.

    This is deterministic templating. The LLM-side skill replaces or
    refines the message before commit; this is a default.
    """
    if not paths:
        return "chore: no changes"
    # Detect conventional-prefix convention from samples.
    prefix_count = sum(
        1
        for s in samples
        if re.match(r"^(feat|fix|chore|docs|refactor|perf|test|style|build|ci|revert)(\(|:|!)", s)
    )
    use_prefix = prefix_count >= 7

    # Pick a prefix based on file types changed.
    if any(p.endswith((".md", ".txt")) for p in paths) and not any(
        p.endswith((".py", ".ts", ".js", ".go", ".rs")) for p in paths
    ):
        prefix = "docs"
    elif any("test" in p.lower() for p in paths) and not any(
        ("src/" in p or "lib/" in p) for p in paths
    ):
        prefix = "test"
    else:
        prefix = "chore"

    n = len(paths)
    head = paths[0].split("/")[-1] if paths else "change"
    body = f"update {head}" + (f" and {n - 1} more file{'s' if n > 2 else ''}" if n > 1 else "")
    if use_prefix:
        return f"{prefix}: {body}"
    return body


def commit_object(commit: str) -> tuple[str, list[str]]:
    """The tree and parents a commit object records, read from the object itself.

    Grafts (the legacy info/grafts file) change the ancestry that rev-list and
    diff-tree report for a commit, but never the commit object's own lines.
    """
    tree = ""
    parents: list[str] = []
    for line in run_git(["cat-file", "commit", commit]).split("\n"):
        if not line:
            break
        key, _, value = line.partition(" ")
        if key == "tree" and not tree:
            tree = value
        elif key == "parent":
            parents.append(value)
    if not tree:
        raise ClassifyError(f"commit {commit} names no tree")
    return tree, parents


def verify_commit(options: dict, candidates: list[str], result: dict) -> int:
    """Check that HEAD records exactly the approved candidates and message."""
    head = head_commit()
    if head is None:
        raise ClassifyError("there is no commit to verify: HEAD does not exist")
    head_tree, parents = commit_object(head)
    parent = parents[0] if parents else "none"
    merge = len(parents) > 1
    parent_tree = commit_object(parent)[0] if parents else None
    recorded = tree_entries(head_tree, candidates)
    trees = [recorded] + ([tree_entries(parent_tree, candidates)] if parent_tree else [])
    type_changes = commit_type_changes(candidates, trees)

    entries: dict[str, str | None] = {}
    for path in candidates:
        entry = recorded.get(path)
        entries[path] = f"{entry[0]} {entry[1]}" if entry else None
    commit_digest = digest_of(parent, entries)

    # The recorded first parent's tree against the commit's tree, named explicitly.
    if parent_tree:
        changed = run_git(["diff-tree", "-r", "--no-renames", "--name-only", "-z", parent_tree, head_tree])
    else:
        changed = run_git(["ls-tree", "-r", "--full-tree", "--name-only", "-z", head_tree])
    extra_paths = [p for p in changed.split("\x00") if p and p not in candidates]

    message_match = None
    if options["expect_message"] is not None:
        try:
            expected = Path(options["expect_message"]).read_bytes()
        except OSError as e:
            raise ClassifyError(f"cannot read the expected message file: {e}") from e
        actual = subprocess.run(
            ["git", "log", "-1", "--format=%B", head], capture_output=True, check=False
        )
        if actual.returncode != 0:
            raise ClassifyError(f"git log failed: {actual.stderr.decode('utf-8', 'replace').strip()}")
        message_match = actual.stdout.rstrip(b"\n") == expected.rstrip(b"\n")

    problems = []
    if merge:
        problems.append("HEAD is a merge commit, so it may hold changes that were never shown")
    if commit_digest != options["verify_commit"].strip().lower():
        problems.append("the committed content of the candidates differs from the approved digest")
    if extra_paths:
        problems.append("the commit holds paths that are not candidates")
    if type_changes:
        problems.append("a commit holds an approved path as something other than a file: " + ", ".join(type_changes))
    if message_match is False:
        problems.append("the commit message differs from the approved message")

    out = {
        "commit_check": "mismatch" if problems else "match",
        "commit": head,
        "parent": parent,
        "commit_digest": commit_digest,
        "extra_paths": extra_paths,
        "message_match": message_match,
        "candidates": candidates,
        "warnings": result["warnings"],
        "sibling_repo": result["sibling_repo"],
        "session_repo": result["session_repo"],
        "repo_root": result["repo_root"],
        "working_dir": result["working_dir"],
        "reason": "; ".join(problems),
    }
    print(json.dumps(out, indent=2))
    return 1 if problems else 0


def classify(options: dict, result: dict) -> int:
    root = Path(result["repo_root"])
    if options["verify_commit"] is not None:
        check_spelling(options["candidates"])
        candidates = list(dict.fromkeys(os.path.normpath(p) for p in options["candidates"]))
        result["candidates"] = candidates
        return verify_commit(options, candidates, result)

    candidates = normalise_candidates(options["candidates"], root)
    result["candidates"] = candidates
    head = head_commit()
    records = index_records(sorted(set(candidates) | {a for p in candidates for a in ancestors(p)}))
    check_candidates(candidates, root, head, records)
    refuse_skip_worktree(candidates)

    unmerged_all = unmerged_paths(records)
    unmerged = [p for p in candidates if p in unmerged_all]
    after = prospective_entries(candidates, root, head)
    before = head_entries(head, candidates)
    changed = [p for p in candidates if after[p] != before[p] or p in unmerged]
    result["changed_candidates"] = changed
    result["unchanged_candidates"] = [p for p in candidates if p not in changed]
    try:
        result["other_changed_paths"] = [p for p in status_paths() if p not in candidates]
    except ClassifyError:
        result["other_changed_paths"] = []
        result["warnings"].append("other changes could not be listed")
    result["unmerged_files"] = unmerged

    warnings: list[str] = result["warnings"]
    blocked, reasons, name_warnings = detect_blocks(candidates, root)
    indexed = {p for p, _mode, _stage in records}
    for p in ignored_candidates(candidates):
        if p in indexed:
            warnings.append(f"{p} (matches .gitignore but is staged)")
        elif p not in blocked and os.path.lexists(str(root / p)):
            raise ClassifyError(
                f"{p}: ignored, not staged; git add would refuse it, so it cannot be committed by this path"
            )
    warnings.extend(name_warnings)

    digest = digest_of(head or "none", after)
    words = options.get("scanner_words")
    if words:
        scan: list[str] = []
        for p in candidates:
            full = root / p
            if full.is_symlink():
                warnings.append(f"{p} (symbolic link, not content-scanned)")
            elif p in changed and full.is_file():
                scan.append(p)
        for p in run_content_scanner(words, scan, root):
            if p not in blocked:
                blocked.append(p)
                reasons[p] = "content scanner finding"
            else:
                reasons[p] = f"{reasons[p]}; content scanner finding"
        if digest_of(head or "none", prospective_entries(candidates, root, head)) != digest:
            raise ClassifyError("the candidates changed while the content scanner ran; run the classifier again")

    result["patch_digest"] = digest
    result["blocked_files"] = blocked
    result["block_reasons"] = reasons
    digest_changed = options["expect_digest"] is not None and options["expect_digest"].strip().lower() != digest

    diff_stat = diff_stat_of(changed, before, after, root)
    samples = sample_commit_messages(10)
    result["diff_stat"] = diff_stat
    result["sample_messages"] = samples
    result["suggested_message"] = propose_message(samples, changed, diff_stat) if changed else ""

    notes = []
    if not changed:
        status = "clean"
    elif unmerged:
        status = "unmerged"
        notes.append(CONFLICT_REASON)
    elif blocked:
        status = "blocked"
    elif digest_changed:
        status = "changed_since_review"
    elif result["sibling_repo"]:
        status = "sibling_confirm"
    else:
        status = "safe"
    if digest_changed:
        notes.append("the candidates changed since the patch digest was shown")
    result["tree_status"] = status
    result["reason"] = "; ".join(notes)
    print(json.dumps(result, indent=2))
    return 0


def main() -> int:
    # Every git call reads the real objects: a replace ref must not change what
    # HEAD, its parent, a tree entry or a blob is said to hold.
    os.environ["GIT_NO_REPLACE_OBJECTS"] = "1"
    try:
        options = parse_args(sys.argv[1:])
    except UsageError as e:
        print(f"{PROG}: {e}", file=sys.stderr)
        print(USAGE, file=sys.stderr)
        return 2

    scanner = options["content_scanner"]
    result = {
        "tree_status": "error",
        "candidates": [],
        "changed_candidates": [],
        "unchanged_candidates": [],
        "other_changed_paths": [],
        "blocked_files": [],
        "block_reasons": {},
        "unmerged_files": [],
        "warnings": [] if scanner is not None else [HEURISTICS_NOTICE],
        "sibling_repo": None,
        "session_repo": None,
        "repo_root": None,
        "working_dir": None,
        "content_scan": scanner if scanner is not None else "none",
        "patch_digest": None,
        "sample_messages": [],
        "suggested_message": "",
        "diff_stat": "",
        "reason": "",
    }
    try:
        cwd = os.getcwd()
        result["working_dir"] = str(Path(cwd).resolve())
        # Find both roots first, so the sibling flag is known whichever error follows.
        root = toplevel_at(cwd)
        session_repo = toplevel_at(options["session_repo"])
        if root is not None:
            result["repo_root"] = str(root)
        if session_repo is not None:
            result["session_repo"] = str(session_repo)
        if root is not None and session_repo is not None:
            result["sibling_repo"] = session_repo != root
        if root is None:
            raise ClassifyError(f"not inside a git working tree: {cwd}")
        require_environment_matches(cwd, root)
        require_root_cwd(root)
        if session_repo is None:
            raise ClassifyError(
                f"session repo is not inside a git repository: {options['session_repo']}"
            )
        return classify(options, result)
    except ClassifyError as e:
        result["tree_status"] = "error"
        result["reason"] = str(e)
        print(json.dumps(result, indent=2))
        return 1
    except Exception as e:  # every failure still reaches the caller as JSON (JavaScript Object Notation)
        result["tree_status"] = "error"
        result["reason"] = f"unexpected error: {type(e).__name__}: {e}"
        print(json.dumps(result, indent=2))
        return 1


if __name__ == "__main__":
    sys.exit(main())
