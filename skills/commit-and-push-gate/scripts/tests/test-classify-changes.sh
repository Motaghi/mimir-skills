#!/bin/sh
# classify_changes.py: sibling check, a repository with no commits, the block list, conflicts, ignored files,
# usage, the digest and commit check, the content scanner, the root check and single-file refusals.
set -eu
H=$(cd "$(dirname "$0")/.." && pwd)
if [ -n "${TMPDIR:-}" ]; then D=$(mktemp -d "$TMPDIR/classify.XXXXXX"); else D=$(mktemp -d); fi
trap 'rm -rf "$D"' EXIT
# Keep the machine's git configuration and any inherited repository out of the fixtures.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME="$D"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR XDG_CONFIG_HOME
PY=${PYTHON:-python3}
status() { printf '%s' "$1" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["tree_status"])'; }
field() { printf '%s' "$1" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$2"; }
# check OUTPUT EXPR: exit 0 when the Python expression EXPR holds for d, the classifier's JSON (JavaScript Object Notation) output
check() { printf '%s' "$1" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if eval(sys.argv[1]) else 1)' "$2"; }
# cls DIR ARGS...: run the classifier from DIR; output in $out, exit code in $rc, stderr in $D/err
cls() { dir=$1; shift; if out=$(cd "$dir" && "$PY" "$H/classify_changes.py" "$@" 2>"$D/err"); then rc=0; else rc=$?; fi; }
commit_paths() { r=$1; shift; git -C "$r" --literal-pathspecs add -- "$@"; git -C "$r" --literal-pathspecs commit --quiet -m test -- "$@"; }
mkrepo() {
  git init --quiet "$1"; git -C "$1" config user.email t@example.com; git -C "$1" config user.name t
  echo base > "$1/base.txt"; git -C "$1" add base.txt; git -C "$1" commit --quiet -m "init"
}
mkrepo "$D/session"; mkrepo "$D/other"
echo change > "$D/other/new.txt"

# s1: changes live in another repository than the session's: sibling_confirm
out=$(cd "$D/other" && "$PY" "$H/classify_changes.py" --session-repo "$D/session" -- new.txt)
[ "$(status "$out")" = sibling_confirm ] || { echo "s1: expected sibling_confirm: $out"; exit 1; }
[ "$(field "$out" sibling_repo)" = True ] || { echo "s1: sibling_repo not true: $out"; exit 1; }

# s2: session repo given as a subfolder of the changed repository: safe
mkdir "$D/other/sub"
out=$(cd "$D/other" && "$PY" "$H/classify_changes.py" --session-repo "$D/other/sub" -- new.txt)
check "$out" 'd["tree_status"] == "safe" and d["sibling_repo"] is False' || { echo "s2: expected safe, not a sibling: $out"; exit 1; }

# s3: the same through the environment variable
out=$(cd "$D/other" && SESSION_REPO="$D/session" "$PY" "$H/classify_changes.py" -- new.txt)
check "$out" 'd["tree_status"] == "sibling_confirm" and d["sibling_repo"] is True' || { echo "s3: env var ignored: $out"; exit 1; }

# s5: a session path that is not a repository is an error, exit 1
if (cd "$D/other" && "$PY" "$H/classify_changes.py" --session-repo "$D" -- new.txt >"$D/o5" 2>&1); then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] || { echo "s5: exit $rc, want 1"; exit 1; }
check "$(cat "$D/o5")" 'd["tree_status"] == "error" and d["reason"].startswith("session repo is not inside a git repository")' || { echo "s5: wrong error: $(cat "$D/o5")"; exit 1; }

# s6: an inherited GIT_DIR and GIT_WORK_TREE that point at the candidate repository do not make a
# separate session repository read as the same one
[ "$(cd "$D/session" && GIT_DIR="$D/other/.git" GIT_WORK_TREE="$D/other" git rev-parse --show-toplevel)" = "$(cd "$D/other" && pwd -P)" ] || { echo "s6: fixture variables do not redirect the session probe"; exit 1; }
out=$(cd "$D/other" && GIT_DIR="$D/other/.git" GIT_WORK_TREE="$D/other" "$PY" "$H/classify_changes.py" --session-repo "$D/session" -- new.txt)
check "$out" 'd["tree_status"] == "sibling_confirm" and d["sibling_repo"] is True' || { echo "s6: inherited repository variables hid the sibling: $out"; exit 1; }
# and an inherited GIT_DIR that selects another repository than the current directory's is an error
if out=$(cd "$D/session" && GIT_DIR="$D/other/.git" GIT_WORK_TREE="$D/session" "$PY" "$H/classify_changes.py" --session-repo "$D/session" -- base.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "the environment selects another repository" in d["reason"]' || { echo "s6: a redirected candidate repository not refused (exit $rc): $out"; exit 1; }

# b1: a blocked file wins over everything, a sibling repository included
echo k > "$D/other/prod.pem"
out=$(cd "$D/other" && "$PY" "$H/classify_changes.py" --session-repo "$D/session" -- new.txt prod.pem)
check "$out" 'd["tree_status"] == "blocked" and d["sibling_repo"] is True and d["blocked_files"] == ["prod.pem"]' || { echo "b1: expected blocked over sibling_confirm: $out"; exit 1; }

# c1: a repository with no commits does not crash
git init --quiet "$D/empty"; echo first > "$D/empty/a.txt"
if out=$(cd "$D/empty" && "$PY" "$H/classify_changes.py" --session-repo "$D/empty" -- a.txt 2>"$D/e1"); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] || { echo "c1: no-commit repo exit $rc: $(cat "$D/e1")"; exit 1; }
[ "$(status "$out")" = safe ] || { echo "c1: expected safe: $out"; exit 1; }
blob=$(git -C "$D/empty" hash-object -- a.txt)
want=$("$PY" -c 'import hashlib,sys; print(hashlib.sha256(b"none\na.txt\x00100644 " + sys.argv[1].encode() + b"\n").hexdigest())' "$blob")
[ "$(field "$out" patch_digest)" = "$want" ] || { echo "c1: empty-repository digest $(field "$out" patch_digest), want $want"; exit 1; }
git -C "$D/empty" add a.txt
out=$(cd "$D/empty" && "$PY" "$H/classify_changes.py" --session-repo "$D/empty" -- a.txt)
check "$out" 'd["tree_status"] == "safe" and "a.txt" in d["diff_stat"]' || { echo "c1: staged file not safe or not in diff stat: $out"; exit 1; }

# m1: a real merge conflict is never safe
mkrepo "$D/conf"; git -C "$D/conf" branch -M main
git -C "$D/conf" checkout --quiet -b side; echo side > "$D/conf/base.txt"; git -C "$D/conf" commit --quiet -am side
git -C "$D/conf" checkout --quiet main; echo main > "$D/conf/base.txt"; git -C "$D/conf" commit --quiet -am main
git -C "$D/conf" merge side >/dev/null 2>&1 || true
out=$(cd "$D/conf" && "$PY" "$H/classify_changes.py" --session-repo "$D/conf" -- base.txt)
[ "$(status "$out")" = unmerged ] || { echo "m1: conflict not refused: $out"; exit 1; }
check "$out" 'd["unmerged_files"] == ["base.txt"]' || { echo "m1: conflicted file not named cleanly: $out"; exit 1; }
check "$out" '"unresolved merge conflicts" in d["reason"]' || { echo "m1: reason missing: $out"; exit 1; }
# after resolving and staging, the tree is safe again
echo resolved > "$D/conf/base.txt"; git -C "$D/conf" add base.txt
out=$(cd "$D/conf" && "$PY" "$H/classify_changes.py" --session-repo "$D/conf" -- base.txt)
[ "$(status "$out")" = safe ] || { echo "m1: resolved tree not safe: $out"; exit 1; }

# i1: a force-added ignored file produces the warning (check-ignore must really run)
mkrepo "$D/ign"; echo '*.log' > "$D/ign/.gitignore"; git -C "$D/ign" add .gitignore; git -C "$D/ign" commit --quiet -m ignore
echo x > "$D/ign/debug.log"; git -C "$D/ign" add -f debug.log
out=$(cd "$D/ign" && "$PY" "$H/classify_changes.py" --session-repo "$D/ign" -- debug.log)
printf '%s' "$out" | grep -q 'debug.log (matches .gitignore but is staged)' || { echo "i1: ignored-file warning missing: $out"; exit 1; }

# i2: a check-ignore failure (exit other than 0 or 1) is reported, not swallowed
mkdir "$D/shim"; real_git=$(command -v git)
printf '#!/bin/sh\ncase " $* " in *" check-ignore "*) echo "fatal: simulated failure" >&2; exit 128;; esac\nexec %s "$@"\n' "$real_git" > "$D/shim/git"
chmod +x "$D/shim/git"
if out=$(cd "$D/ign" && PATH="$D/shim:$PATH" "$PY" "$H/classify_changes.py" --session-repo "$D/ign" -- debug.log); then rc=0; else rc=$?; fi
[ "$rc" -eq 1 ] || { echo "i2: check-ignore failure exit $rc, want 1: $out"; exit 1; }
[ "$(status "$out")" = error ] || { echo "i2: not reported as error: $out"; exit 1; }
printf '%s' "$out" | grep -q 'check-ignore failed (exit 128)' || { echo "i2: reason missing: $out"; exit 1; }

# u1: an unknown argument is a usage error, exit 2, even with a valid session repository
if (cd "$D/other" && "$PY" "$H/classify_changes.py" --session-repo "$D/other" --nonsense -- new.txt >"$D/u1.out" 2>"$D/u1.err"); then rc=0; else rc=$?; fi
[ "$rc" -eq 2 ] && [ ! -s "$D/u1.out" ] && grep -q -- 'unknown argument --nonsense' "$D/u1.err" || { echo "u1: exit $rc, want 2 with the unknown-argument message: $(cat "$D/u1.err")"; exit 1; }

# u2: the session repository and the candidates are required; two option pairs are refused
if (cd "$D/other" && env -u SESSION_REPO "$PY" "$H/classify_changes.py" -- new.txt >"$D/u2.out" 2>"$D/u2.err"); then rc=0; else rc=$?; fi
[ "$rc" -eq 2 ] && [ ! -s "$D/u2.out" ] && grep -q -- '--session-repo is required' "$D/u2.err" || { echo "u2: missing session repo not refused (exit $rc)"; exit 1; }
cls "$D/other" --session-repo "$D/other"
[ "$rc" -eq 2 ] && grep -q 'give the candidate paths after --' "$D/err" || { echo "u2: missing candidates not refused (exit $rc)"; exit 1; }
cls "$D/other" --session-repo "$D/other" --expect-digest abc --verify-commit abc -- new.txt
[ "$rc" -eq 2 ] || { echo "u2: --expect-digest with --verify-commit exit $rc, want 2"; exit 1; }
cls "$D/other" --session-repo "$D/other" --expect-message "$D/err" -- new.txt
[ "$rc" -eq 2 ] || { echo "u2: --expect-message without --verify-commit exit $rc, want 2"; exit 1; }

# o1: only the candidates are classified; a changed .env that is not a candidate does not block
mkrepo "$D/only"; echo app > "$D/only/app.txt"; echo KEY=x > "$D/only/.env"
cls "$D/only" --session-repo "$D/only" -- app.txt
check "$out" 'd["tree_status"] == "safe" and d["blocked_files"] == [] and d["other_changed_paths"] == [".env"]' || { echo "o1: non-candidate affected the verdict: $out"; exit 1; }
check "$out" '"file-name heuristics only, not a secret scanner" in d["warnings"] and d["content_scan"] == "none"' || { echo "o1: heuristics notice missing: $out"; exit 1; }
check "$out" '"app.txt" in d["diff_stat"]' || { echo "o1: untracked candidate missing from diff stat: $out"; exit 1; }
cls "$D/only" --session-repo "$D/only" -- .env
check "$out" 'd["tree_status"] == "blocked" and d["blocked_files"] == [".env"] and ".env" in d["block_reasons"]' || { echo "o1: .env candidate not blocked: $out"; exit 1; }

# d1: the patch digest binds the candidates' content; a change since review is caught
mkrepo "$D/dig"; printf one > "$D/dig/a.txt"; printf x > "$D/dig/b.txt"
cls "$D/dig" --session-repo "$D/dig" -- a.txt; d1=$(field "$out" patch_digest)
printf y > "$D/dig/b.txt"
cls "$D/dig" --session-repo "$D/dig" --expect-digest "$d1" -- a.txt
check "$out" 'd["tree_status"] == "safe"' || { echo "d1: unrelated change moved the digest: $out"; exit 1; }
printf two > "$D/dig/a.txt"
cls "$D/dig" --session-repo "$D/dig" --expect-digest "$d1" -- a.txt
check "$out" 'd["tree_status"] == "changed_since_review"' || { echo "d1: candidate change not caught: $out"; exit 1; }

# v1, v2: the commit check matches the approved commit and refuses a changed one
mkrepo "$D/v1"; printf one > "$D/v1/a.txt"
cls "$D/v1" --session-repo "$D/v1" -- a.txt; dv=$(field "$out" patch_digest)
commit_paths "$D/v1" a.txt
cls "$D/v1" --session-repo "$D/v1" --verify-commit "$dv" -- a.txt
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match" and d["message_match"] is None' || { echo "v1: approved commit not matched: $out"; exit 1; }
mkrepo "$D/v2"; printf one > "$D/v2/a.txt"
cls "$D/v2" --session-repo "$D/v2" -- a.txt; dv=$(field "$out" patch_digest)
printf two > "$D/v2/a.txt"; commit_paths "$D/v2" a.txt
cls "$D/v2" --session-repo "$D/v2" --verify-commit "$dv" -- a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch"' || { echo "v2: changed commit not refused: $out"; exit 1; }

# v3: a commit with a path that is not a candidate is a mismatch
mkrepo "$D/v3"; printf one > "$D/v3/a.txt"; printf x > "$D/v3/extra.txt"
cls "$D/v3" --session-repo "$D/v3" -- a.txt; dv=$(field "$out" patch_digest)
commit_paths "$D/v3" a.txt extra.txt
cls "$D/v3" --session-repo "$D/v3" --verify-commit "$dv" -- a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and d["extra_paths"] == ["extra.txt"]' || { echo "v3: extra path not caught: $out"; exit 1; }

# v4: the commit message must equal the approved message
mkrepo "$D/v4"; printf one > "$D/v4/a.txt"
cls "$D/v4" --session-repo "$D/v4" -- a.txt; dv=$(field "$out" patch_digest)
commit_paths "$D/v4" a.txt
printf other > "$D/msg.txt"
cls "$D/v4" --session-repo "$D/v4" --verify-commit "$dv" --expect-message "$D/msg.txt" -- a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and d["message_match"] is False and d["extra_paths"] == []' || { echo "v4: wrong message not caught: $out"; exit 1; }
printf 'test\n' > "$D/msg.txt"
cls "$D/v4" --session-repo "$D/v4" --verify-commit "$dv" --expect-message "$D/msg.txt" -- a.txt
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match" and d["message_match"] is True' || { echo "v4: right message not matched: $out"; exit 1; }

# v5: a merge commit is never a match, even when its digest, paths and message all match
mkrepo "$D/v5"; git -C "$D/v5" branch -M main
git -C "$D/v5" checkout --quiet -b side; printf one > "$D/v5/a.txt"; commit_paths "$D/v5" a.txt
git -C "$D/v5" checkout --quiet main; printf one > "$D/v5/a.txt"
cls "$D/v5" --session-repo "$D/v5" -- a.txt; dv=$(field "$out" patch_digest)
"$PY" -c 'import os,sys; os.remove(sys.argv[1])' "$D/v5/a.txt"
git -C "$D/v5" merge --quiet --no-ff -m test side
printf 'test\n' > "$D/msg5.txt"
cls "$D/v5" --session-repo "$D/v5" --verify-commit "$dv" --expect-message "$D/msg5.txt" -- a.txt
check "$out" 'd["extra_paths"] == [] and d["message_match"] is True and d["commit_digest"] == "'"$dv"'"' || { echo "v5: fixture does not isolate the merge rule: $out"; exit 1; }
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and "merge commit" in d["reason"]' || { echo "v5: merge commit not refused: $out"; exit 1; }

# v6: the commit check reads the commits only; the working tree may have moved on
mkrepo "$D/v6"; printf one > "$D/v6/a.txt"
cls "$D/v6" --session-repo "$D/v6" -- a.txt; dv=$(field "$out" patch_digest)
commit_paths "$D/v6" a.txt
"$PY" -c 'import os,sys; os.remove(sys.argv[1]); os.mkdir(sys.argv[1])' "$D/v6/a.txt"
cls "$D/v6" --session-repo "$D/v6" --verify-commit "$dv" -- a.txt
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "v6: verify read the working tree: $out"; exit 1; }

# v7: with core.symlinks=false a link checked out as a plain file keeps mode 120000 in the digest
mkrepo "$D/v7"; git -C "$D/v7" config core.symlinks false
blob=$(printf base.txt | git -C "$D/v7" hash-object -w --stdin)
git -C "$D/v7" update-index --add --cacheinfo "120000,$blob,link"; git -C "$D/v7" commit --quiet -m link
git -C "$D/v7" checkout --quiet -- link
printf other.txt > "$D/v7/link"
cls "$D/v7" --session-repo "$D/v7" -- link; dv=$(field "$out" patch_digest)
commit_paths "$D/v7" link
[ "$(git -C "$D/v7" ls-tree HEAD -- link | cut -c1-6)" = 120000 ] || { echo "v7: fixture lost the link mode"; exit 1; }
cls "$D/v7" --session-repo "$D/v7" --verify-commit "$dv" -- link
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "v7: emulated link digest differs from the commit: $out"; exit 1; }

# c2: the content scanner runs once per changed candidate file, by absolute path, and fails closed
mkrepo "$D/scan"; printf 'KEY = "x"' > "$D/scan/config.py"
for code in 0 1 3; do printf '#!/bin/sh\nexit %s\n' "$code" > "$D/exit$code.sh"; chmod +x "$D/exit$code.sh"; done
printf '#!/bin/sh\nsleep 15\n' > "$D/slow.sh"; chmod +x "$D/slow.sh"
cls "$D/scan" --session-repo "$D/scan" --content-scanner "$D/exit0.sh" -- config.py
check "$out" 'd["tree_status"] == "safe" and d["content_scan"].endswith("exit0.sh")' || { echo "c2: clean scan not safe: $out"; exit 1; }
cls "$D/scan" --session-repo "$D/scan" --content-scanner "$D/exit1.sh" -- config.py
check "$out" 'd["tree_status"] == "blocked" and d["blocked_files"] == ["config.py"] and d["block_reasons"]["config.py"] == "content scanner finding"' || { echo "c2: finding not blocked: $out"; exit 1; }
cls "$D/scan" --session-repo "$D/scan" --content-scanner "$D/exit3.sh" -- config.py
[ "$rc" -eq 1 ] && [ "$(status "$out")" = error ] || { echo "c2: scanner exit 3 not an error (exit $rc): $out"; exit 1; }
cls "$D/scan" --session-repo "$D/scan" --content-scanner "$D/slow.sh" -- config.py
[ "$rc" -eq 1 ] && [ "$(status "$out")" = error ] || { echo "c2: scanner timeout not an error (exit $rc): $out"; exit 1; }
printf '#!/bin/sh\necho changed >> "$1"\nexit 0\n' > "$D/edit.sh"; chmod +x "$D/edit.sh"
cls "$D/scan" --session-repo "$D/scan" --content-scanner "$D/edit.sh" -- config.py
[ "$rc" -eq 1 ] && [ "$(status "$out")" = error ] || { echo "c2: change during the scan not caught (exit $rc): $out"; exit 1; }
mkrepo "$D/spaces"; printf a > "$D/spaces/my config.py"; printf b > "$D/spaces/notes.txt"; printf c > "$D/spaces/other.txt"
"$PY" -c 'import os,sys; os.remove(sys.argv[1])' "$D/spaces/base.txt"
printf '#!/bin/sh\nprintf "%%s\\n" "$#:$*" >> "%s"\nexit 0\n' "$D/scan.log" > "$D/record.sh"; chmod +x "$D/record.sh"
cls "$D/spaces" --session-repo "$D/spaces" --content-scanner "$D/record.sh" -- 'my config.py' notes.txt base.txt
root=$(cd "$D/spaces" && pwd -P)
[ "$(status "$out")" = safe ] || { echo "c2: scan of a spaced path not safe: $out"; exit 1; }
[ "$(sort "$D/scan.log")" = "$(printf '1:%s\n1:%s\n' "$root/my config.py" "$root/notes.txt" | sort)" ] || { echo "c2: scanner got the wrong arguments: $(cat "$D/scan.log")"; exit 1; }

# r1: the classifier runs only from the repository root
mkrepo "$D/root"; mkdir "$D/root/sub2"; printf one > "$D/root/sub2/a.txt"
cls "$D/root/sub2" --session-repo "$D/root" -- sub2/a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "run from the repository root" in d["reason"]' || { echo "r1: subdirectory run not refused: $out"; exit 1; }

# f1: every candidate must be a single file: a directory, a link to one, a submodule, a missing
# untracked path, a path outside the root, and a deleted directory that HEAD holds as a tree
mkrepo "$D/single"; mkdir "$D/single/dir" "$D/single/gone"; printf a > "$D/single/dir/a.txt"; printf b > "$D/single/gone/b.txt"
commit_paths "$D/single" gone/b.txt
"$PY" -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$D/single/gone"
ln -s dir "$D/single/linkdir"; printf o > "$D/outside.txt"
mkrepo "$D/module"
git -C "$D/single" -c protocol.file.allow=always submodule --quiet add -- "$D/module" sub
for cand in dir linkdir sub ghost.txt ../outside.txt gone; do
  cls "$D/single" --session-repo "$D/single" -- "$cand"
  [ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "not a single file" in d["reason"] and "file-name heuristics only, not a secret scanner" in d["warnings"]' || { echo "f1: $cand not refused with the notice (exit $rc): $out"; exit 1; }
done

# k1: a staged change whose working copy is back to the HEAD bytes is not a change
mkrepo "$D/staged"; echo edited > "$D/staged/base.txt"; git -C "$D/staged" add base.txt; echo base > "$D/staged/base.txt"
cls "$D/staged" --session-repo "$D/staged" -- base.txt
check "$out" 'd["tree_status"] == "clean" and d["unchanged_candidates"] == ["base.txt"]' || { echo "k1: restored file counted as changed: $out"; exit 1; }

# p1: a file name that looks like pathspec magic is classified as a literal name
mkrepo "$D/magic"; echo r > "$D/magic/:(glob)report.txt"
cls "$D/magic" --session-repo "$D/magic" -- ':(glob)report.txt'
[ "$rc" -eq 0 ] && check "$out" 'd["tree_status"] == "safe" and d["changed_candidates"] == [":(glob)report.txt"]' || { echo "p1: leading-colon name not literal (exit $rc): $out"; exit 1; }

# f2: a regular file replacing a tracked directory, and a link to a file outside the root
mkrepo "$D/replace"; mkdir "$D/replace/dir"; printf o > "$D/replace/dir/old.txt"; commit_paths "$D/replace" dir/old.txt
"$PY" -c 'import shutil,sys; shutil.rmtree(sys.argv[1]); open(sys.argv[1], "w").write("new")' "$D/replace/dir"
ln -s "$D/outside.txt" "$D/replace/outlink"
for cand in dir outlink; do
  cls "$D/replace" --session-repo "$D/replace" -- "$cand"
  [ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "not a single file" in d["reason"]' || { echo "f2: $cand not refused (exit $rc): $out"; exit 1; }
done

# w1: with a scanner, every link candidate is named as not scanned, and a name block keeps the scanner reason
mkrepo "$D/warn"; ln -s base.txt "$D/warn/link.txt"; git -C "$D/warn" --literal-pathspecs add -- link.txt; git -C "$D/warn" commit --quiet -m link
printf n > "$D/warn/new.txt"; printf s > "$D/warn/secret.txt"
cls "$D/warn" --session-repo "$D/warn" --content-scanner "$D/exit1.sh" -- link.txt new.txt secret.txt
check "$out" '"link.txt (symbolic link, not content-scanned)" in d["warnings"] and "link.txt" in d["unchanged_candidates"]' || { echo "w1: unchanged link not named: $out"; exit 1; }
check "$out" '"content scanner finding" in d["block_reasons"]["secret.txt"] and d["block_reasons"]["secret.txt"] != "content scanner finding"' || { echo "w1: scanner reason lost beside a name rule: $out"; exit 1; }
printf '#!/bin/sh\nprintf "%%s\\n" "$#:$*" >> "%s"\nexit 0\n' "$D/w1.log" > "$D/w1rec.sh"; chmod +x "$D/w1rec.sh"
printf m > "$D/warn/new.txt"; ln -s base.txt "$D/warn/newlink.txt"
cls "$D/warn" --session-repo "$D/warn" --content-scanner "$D/w1rec.sh" -- link.txt newlink.txt new.txt
check "$out" '"newlink.txt (symbolic link, not content-scanned)" in d["warnings"]' || { echo "w1: changed link not named: $out"; exit 1; }
root=$(cd "$D/warn" && pwd -P)
[ "$(cat "$D/w1.log")" = "1:$root/new.txt" ] || { echo "w1: scanner got a link or missed the file: $(cat "$D/w1.log")"; exit 1; }

# e1: a late block after a content change: the recheck with the same scanner is not stageable,
# and its digest differs from the approved one
printf '#!/bin/sh\nif grep -q two "$1"; then exit 1; fi\nexit 0\n' > "$D/two.sh"; chmod +x "$D/two.sh"
mkrepo "$D/late"; printf one > "$D/late/a.txt"
cls "$D/late" --session-repo "$D/late" --content-scanner "$D/two.sh" -- a.txt; dl=$(field "$out" patch_digest)
[ "$(status "$out")" = safe ] || { echo "e1: approval run not safe: $out"; exit 1; }
printf two > "$D/late/a.txt"
cls "$D/late" --session-repo "$D/late" --expect-digest "$dl" --content-scanner "$D/two.sh" -- a.txt
check "$out" 'd["tree_status"] == "blocked" and d["patch_digest"] != "'"$dl"'"' || { echo "e1: late block or moved digest not shown: $out"; exit 1; }

# t1: a repository whose directory name ends in a space works from its root
mkrepo "$D/trail "; printf x > "$D/trail /x.txt"
cls "$D/trail " --session-repo "$D/trail " -- x.txt
[ "$rc" -eq 0 ] && check "$out" 'd["tree_status"] == "safe"' || { echo "t1: trailing-space root refused: $out"; exit 1; }

# r2: the wrong-directory error still reports the sibling flag
cls "$D/root/sub2" --session-repo "$D/session" -- sub2/a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and d["sibling_repo"] is True' || { echo "r2: sibling flag missing on the root error: $out"; exit 1; }

# r3: a wrong-directory call names the root problem even when the session path is bad too
cls "$D/root/sub2" --session-repo "$D/plain-missing" -- sub2/a.txt
[ "$rc" -eq 1 ] && check "$out" '"run from the repository root" in d["reason"]' || { echo "r3: wrong directory not named first: $out"; exit 1; }

# f3: a directory replacing a tracked file, and an operand that leaves the root through a link and comes back
mkrepo "$D/rev"; printf f > "$D/rev/dir"; commit_paths "$D/rev" dir
"$PY" -c 'import os,sys; os.remove(sys.argv[1]); os.mkdir(sys.argv[1]); open(sys.argv[1] + "/new.txt", "w").write("n")' "$D/rev/dir"
mkdir -p "$D/sib/inner"; printf s > "$D/sib/a.txt"; printf r > "$D/rev/a.txt"; ln -s "$D/sib/inner" "$D/rev/jump"
for cand in dir/new.txt jump/../a.txt; do
  cls "$D/rev" --session-repo "$D/rev" -- "$cand"
  [ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "not a single file" in d["reason"]' || { echo "f3: $cand not refused (exit $rc): $out"; exit 1; }
done

# g1: an already staged deletion commits through the skill's flow and verifies
mkrepo "$D/gone"; git -C "$D/gone" rm --quiet base.txt
cls "$D/gone" --session-repo "$D/gone" -- base.txt; dg=$(field "$out" patch_digest)
check "$out" 'd["tree_status"] == "safe" and d["changed_candidates"] == ["base.txt"] and "deleted" in d["diff_stat"]' || { echo "g1: staged deletion not safe: $out"; exit 1; }
git -C "$D/gone" --literal-pathspecs commit --quiet -m test -- base.txt
cls "$D/gone" --session-repo "$D/gone" --verify-commit "$dg" -- base.txt
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "g1: staged deletion commit not matched: $out"; exit 1; }

# x1: a skip-worktree (sparse checkout) candidate is refused by name, whether it is missing from disk,
# which would otherwise read as a deletion git add refuses, or present with other bytes
mkrepo "$D/sparse"; printf b > "$D/sparse/b.txt"; commit_paths "$D/sparse" b.txt
git -C "$D/sparse" update-index --skip-worktree base.txt b.txt
"$PY" -c 'import os,sys; os.remove(sys.argv[1])' "$D/sparse/base.txt"; printf changed > "$D/sparse/b.txt"
! (cd "$D/sparse" && git --literal-pathspecs add -- base.txt b.txt) 2>/dev/null || { echo "x1: fixture git add accepted the sparse paths"; exit 1; }
for cand in base.txt b.txt; do
  cls "$D/sparse" --session-repo "$D/sparse" -- "$cand"
  [ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "skip-worktree" in d["reason"] and d["reason"].startswith("'"$cand"':")' || { echo "x1: sparse $cand not refused (exit $rc): $out"; exit 1; }
done

# n1: where git cannot read a mode from the file system, the commit keeps HEAD's mode, whatever
# the index holds: an executable under core.fileMode=false and an emulated link, both removed
# from the index and rewritten, and a mode change staged only in the index
mkrepo "$D/exec"; printf '#!/bin/sh\n' > "$D/exec/x.sh"; git -C "$D/exec" add x.sh
git -C "$D/exec" update-index --chmod=+x x.sh; git -C "$D/exec" commit --quiet -m exec
git -C "$D/exec" config core.fileMode false; git -C "$D/exec" rm --quiet --cached x.sh
printf '#!/bin/sh\necho hi\n' > "$D/exec/x.sh"; chmod -x "$D/exec/x.sh"
cls "$D/exec" --session-repo "$D/exec" -- x.sh; dx=$(field "$out" patch_digest)
check "$out" 'd["changed_candidates"] == ["x.sh"]' || { echo "n1: rewritten executable called unchanged: $out"; exit 1; }
commit_paths "$D/exec" x.sh
cls "$D/exec" --session-repo "$D/exec" --verify-commit "$dx" -- x.sh
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "n1: executable mode digest differs from the commit: $out"; exit 1; }
mkrepo "$D/elink"; git -C "$D/elink" config core.symlinks false
blob=$(printf base.txt | git -C "$D/elink" hash-object -w --stdin)
git -C "$D/elink" update-index --add --cacheinfo "120000,$blob,link"; git -C "$D/elink" commit --quiet -m link
git -C "$D/elink" checkout --quiet -- link; git -C "$D/elink" rm --quiet --cached link; printf other > "$D/elink/link"
cls "$D/elink" --session-repo "$D/elink" -- link; de=$(field "$out" patch_digest)
check "$out" 'd["changed_candidates"] == ["link"]' || { echo "n1: rewritten emulated link called unchanged: $out"; exit 1; }
commit_paths "$D/elink" link
cls "$D/elink" --session-repo "$D/elink" --verify-commit "$de" -- link
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "n1: emulated link digest differs from the commit: $out"; exit 1; }
mkrepo "$D/chmod"; git -C "$D/chmod" config core.fileMode false; git -C "$D/chmod" update-index --chmod=+x base.txt
printf 'changed\n' > "$D/chmod/base.txt"
cls "$D/chmod" --session-repo "$D/chmod" -- base.txt; dm=$(field "$out" patch_digest)
commit_paths "$D/chmod" base.txt
cls "$D/chmod" --session-repo "$D/chmod" --verify-commit "$dm" -- base.txt
[ "$rc" -eq 0 ] && check "$out" 'd["commit_check"] == "match"' || { echo "n1: staged-only mode change predicted wrongly: $out"; exit 1; }

# a1: the diff stat comes from HEAD and the prospective content: a file recreated after a staged
# deletion is a modification, an empty new file has 0 lines, and an ignored file that is not
# staged is an error
mkrepo "$D/stat"; git -C "$D/stat" rm --quiet base.txt; printf 'changed\n' > "$D/stat/base.txt"; : > "$D/stat/empty.txt"
cls "$D/stat" --session-repo "$D/stat" -- base.txt empty.txt
check "$out" '"base.txt | +1 -1" in d["diff_stat"] and "empty.txt | new file, 0 lines" in d["diff_stat"]' || { echo "a1: wrong diff stat: $out"; exit 1; }
printf '*.log\n' > "$D/stat/.gitignore"; printf l > "$D/stat/x.log"
cls "$D/stat" --session-repo "$D/stat" -- x.log
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "ignored, not staged" in d["reason"]' || { echo "a1: unstaged ignored file not refused: $out"; exit 1; }

# z1: the size limit is 10,000,000 bytes
mkrepo "$D/size"
"$PY" -c 'import sys; open(sys.argv[1], "wb").write(bytes(10000000)); open(sys.argv[2], "wb").write(bytes(10000001))' "$D/size/at.bin" "$D/size/over.bin"
cls "$D/size" --session-repo "$D/size" -- at.bin
check "$out" 'd["tree_status"] == "safe" and d["blocked_files"] == []' || { echo "z1: 10,000,000 bytes blocked: $out"; exit 1; }
cls "$D/size" --session-repo "$D/size" -- over.bin
check "$out" 'd["tree_status"] == "blocked" and d["block_reasons"]["over.bin"] == "over 10 MB"' || { echo "z1: 10,000,001 bytes not blocked: $out"; exit 1; }

# a2: the diff stat counts the bytes git stores: a clean filter's line endings, and a final newline
mkrepo "$D/clean"; printf '*.txt text eol=lf\n' > "$D/clean/.gitattributes"; commit_paths "$D/clean" .gitattributes
printf 'one\r\ntwo\r\n' > "$D/clean/a.txt"; printf 'base' > "$D/clean/base.txt"
cls "$D/clean" --session-repo "$D/clean" -- a.txt base.txt
check "$out" '"base.txt | +1 -1" in d["diff_stat"] and "a.txt | new file, 2 lines" in d["diff_stat"]' || { echo "a2: wrong diff stat: $out"; exit 1; }
commit_paths "$D/clean" a.txt; printf 'one\r\ntwo\r\nthree\r\n' > "$D/clean/a.txt"
cls "$D/clean" --session-repo "$D/clean" -- a.txt
check "$out" '"a.txt | +1 -0" in d["diff_stat"]' || { echo "a2: clean filter not applied to the stat: $out"; exit 1; }
# a git shim records the object environment of every blob the stat writes, can fail its read of
# the candidate, or can change the candidate just before that read, as a parallel edit would
mkdir "$D/objshim" "$D/alt"
cat > "$D/objshim/git" <<'EOF'
#!/bin/sh
case " $* " in *" hash-object -w "*)
  printf '%s|%s\n' "${GIT_OBJECT_DIRECTORY:-}" "${GIT_ALTERNATE_OBJECT_DIRECTORIES:-}" >> "$SHIM_LOG"
  for a do last=$a; done
  case "$SHIM_MODE" in
    fail) exit 1;;
    edit) [ "$last" = --stdin ] || printf 'edited\n' >> "$last";;
    delete) [ "$last" = --stdin ] || rm -f -- "$last";;
    restore) if [ "$last" != --stdin ]; then
        cp -p -- "$last" "$SHIM_LOG.keep"; printf 'edited\n' >> "$last"
        "$REAL_GIT" "$@"; code=$?; cp -p -- "$SHIM_LOG.keep" "$last"; exit $code
      fi;;
  esac;;
esac
exec "$REAL_GIT" "$@"
EOF
chmod +x "$D/objshim/git"
shim_cls() { : > "$D/objshim.log"; if out=$(cd "$D/iso" && PATH="$D/objshim:$PATH" REAL_GIT="$real_git" SHIM_LOG="$D/objshim.log" SHIM_MODE="$1" GIT_ALTERNATE_OBJECT_DIRECTORIES="$D/alt" "$PY" "$H/classify_changes.py" --session-repo "$D/iso" -- a.txt); then rc=0; else rc=$?; fi; objdir=$(head -n 1 "$D/objshim.log" | cut -d'|' -f1); }
mkrepo "$D/iso"; printf 'one\n' > "$D/iso/a.txt"; commit_paths "$D/iso" a.txt; printf 'one\ntwo\n' > "$D/iso/a.txt"
shim_cls observe
[ "$rc" -eq 0 ] && check "$out" '"a.txt | +1 -0" in d["diff_stat"]' || { echo "a2: shimmed stat run failed: $out"; exit 1; }
[ -n "$objdir" ] && [ "$(cut -d'|' -f1 "$D/objshim.log" | sort -u)" = "$objdir" ] || { echo "a2: the stat's writes were not seen in one directory: $(cat "$D/objshim.log")"; exit 1; }
case "$objdir" in "$D/iso"*|"$D/alt"*) echo "a2: the stat wrote under the repository or its alternate: $objdir"; exit 1;; esac
[ -z "$(cut -d'|' -f2 "$D/objshim.log" | tr -d '\n')" ] || { echo "a2: the stat's read inherited the alternates: $(cat "$D/objshim.log")"; exit 1; }
[ ! -e "$objdir" ] && [ -z "$(ls -A "$D/alt")" ] || { echo "a2: object directory left behind or alternate written: $objdir"; exit 1; }
! git -C "$D/iso" cat-file -e "$(git -C "$D/iso" hash-object -- a.txt)" 2>/dev/null || { echo "a2: the new blob reached the repository"; exit 1; }
shim_cls fail
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "could not read the approved blob" in d["reason"] and "clean filter" not in d["reason"]' || { echo "a2: failed read not an error, or a filter named where none is set: $out"; exit 1; }
[ -n "$objdir" ] && [ ! -e "$objdir" ] || { echo "a2: object directory left behind after a failed read: $objdir"; exit 1; }

# a3: the stat never describes other bytes than the digest: a file changed between the digest's
# read and the stat's read, and a clean filter that reads the repository, both stop the run
shim_cls edit
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "changed during the run" in d["reason"]' || { echo "a3: changed second read not refused: $out"; exit 1; }
# a file changed for the isolated read and restored before the rehash, with no filter set, is named as
# inconsistent reads with the cause left open, never blamed on a clean filter
shim_cls restore
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "inconsistent reads" in d["reason"] and "clean filter" not in d["reason"]' || { echo "a3: changed and restored read not named as inconsistent: $out"; exit 1; }
mkrepo "$D/filt"; printf 'RULE\n' > "$D/filt/rules.txt"; printf 'data.txt filter=rules\n' > "$D/filt/.gitattributes"
commit_paths "$D/filt" rules.txt .gitattributes
git -C "$D/filt" config filter.rules.clean 'git show HEAD:rules.txt 2>/dev/null; cat'
printf 'd\n' > "$D/filt/data.txt"
[ "$(git -C "$D/filt" hash-object -- data.txt)" = "$(printf 'RULE\nd\n' | git -C "$D/filt" hash-object --stdin)" ] || { echo "a3: fixture filter does not read the repository"; exit 1; }
cls "$D/filt" --session-repo "$D/filt" -- data.txt
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "cannot be computed apart from the repository" in d["reason"]' || { echo "a3: repository-aware filter not refused: $out"; exit 1; }
# when the isolated read fails instead of differing, the cause is still named: a file deleted
# between the two reads, and a required clean filter that fails apart from the repository
shim_cls delete
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "deleted during the run" in d["reason"]' || { echo "a3: deletion between reads not named: $out"; exit 1; }
mkrepo "$D/filt2"; printf 'RULE\n' > "$D/filt2/rules.txt"; printf 'data.txt filter=need\n' > "$D/filt2/.gitattributes"
commit_paths "$D/filt2" rules.txt .gitattributes
git -C "$D/filt2" config filter.need.clean 'git cat-file -e HEAD:rules.txt && cat'; git -C "$D/filt2" config filter.need.required true
printf 'd\n' > "$D/filt2/data.txt"
[ "$(git -C "$D/filt2" hash-object -- data.txt)" = "$(printf 'd\n' | git -C "$D/filt2" hash-object --stdin)" ] || { echo "a3: fixture filter does not pass in the repository"; exit 1; }
cls "$D/filt2" --session-repo "$D/filt2" -- data.txt
[ "$rc" -eq 1 ] && check "$out" 'd["tree_status"] == "error" and "could not read the approved blob" in d["reason"] and "its clean filter may need the repository" in d["reason"] and "deleted" not in d["reason"] and "not approved" not in d["reason"]' || { echo "a3: filter failing apart from the repository not named: $out"; exit 1; }

# a4: lines are counted by git's diff: a one-line edit in a large file, two edits around a large
# run of equal lines, and two distant edits in a file with repeated blank lines; a diff that
# cannot run says the lines were not counted
mkrepo "$D/big"; "$PY" -c 'import sys; open(sys.argv[1], "w").write("x\n" * 20000)' "$D/big/same.txt"; commit_paths "$D/big" same.txt
"$PY" -c 'import sys; open(sys.argv[1], "w").write("x\n" * 9999 + "y\n" + "x\n" * 10000)' "$D/big/same.txt"
cls "$D/big" --session-repo "$D/big" -- same.txt
check "$out" '"same.txt | +1 -1" in d["diff_stat"]' || { echo "a4: one-line edit not counted: $out"; exit 1; }
"$PY" -c 'import sys; open(sys.argv[1], "w").write("a\n" + "x\n" * 19998 + "b\n")' "$D/big/same.txt"
cls "$D/big" --session-repo "$D/big" -- same.txt
check "$out" '"same.txt | +2 -2" in d["diff_stat"]' || { echo "a4: edits around equal lines not counted: $out"; exit 1; }
"$PY" -c 'import sys; open(sys.argv[1], "w").write("".join("line %d\n\n" % i if i % 3 == 0 else "line %d\n" % i for i in range(750)))' "$D/big/code.txt"
commit_paths "$D/big" code.txt
"$PY" -c 'import sys; p = sys.argv[1]; t = open(p).read().splitlines(True); t[5] = "edited one\n"; t[-6] = "edited two\n"; open(p, "w").write("".join(t))' "$D/big/code.txt"
[ "$(wc -l < "$D/big/code.txt" | tr -d ' ')" = 1000 ] || { echo "a4: fixture is not 1,000 lines"; exit 1; }
cls "$D/big" --session-repo "$D/big" -- code.txt
check "$out" '"code.txt | +2 -2" in d["diff_stat"]' || { echo "a4: two distant edits not counted: $out"; exit 1; }
mkrepo "$D/nodiff"; printf '* -diff\n' > "$D/nodiff/.gitattributes"; commit_paths "$D/nodiff" .gitattributes; printf 'changed\n' > "$D/nodiff/base.txt"
cls "$D/nodiff" --session-repo "$D/nodiff" -- base.txt
check "$out" '"base.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a catch-all -diff attribute stopped the count: $out"; exit 1; }
mkrepo "$D/nodiff2"; mkdir -p "$D/nodiff2/.git/info"; printf '* -diff\n' > "$D/nodiff2/.git/info/attributes"; printf 'changed\n' > "$D/nodiff2/base.txt"
cls "$D/nodiff2" --session-repo "$D/nodiff2" -- base.txt
check "$out" '"base.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a -diff attribute in info/attributes stopped the count: $out"; exit 1; }
mkdir "$D/diffshim"
printf '#!/bin/sh\nfor a do [ "$a" = diff ] && exit 1; done\nexec %s "$@"\n' "$real_git" > "$D/diffshim/git"; chmod +x "$D/diffshim/git"
if out=$(cd "$D/big" && PATH="$D/diffshim:$PATH" "$PY" "$H/classify_changes.py" --session-repo "$D/big" -- code.txt); then rc=0; else rc=$?; fi
check "$out" '"code.txt | changed, lines not counted: 1000 -> 1000 lines" in d["diff_stat"]' || { echo "a4: uncounted lines not named: $out"; exit 1; }
# a diff that runs past the time limit is stopped there, and the lines are named as not counted
mkdir "$D/slowdiff"
printf '#!/bin/sh\nfor a do [ "$a" = diff ] && exec sleep 120; done\nexec %s "$@"\n' "$real_git" > "$D/slowdiff/git"; chmod +x "$D/slowdiff/git"
t0=$(date +%s)
if out=$(cd "$D/big" && PATH="$D/slowdiff:$PATH" "$PY" "$H/classify_changes.py" --session-repo "$D/big" -- code.txt); then rc=0; else rc=$?; fi
t1=$(date +%s)
[ "$rc" -eq 0 ] && check "$out" '"code.txt | changed, lines not counted: 1000 -> 1000 lines" in d["diff_stat"]' || { echo "a4: a diff past the time limit not named: $out"; exit 1; }
[ $((t1 - t0)) -ge 10 ] && [ $((t1 - t0)) -lt 40 ] || { echo "a4: the diff was not stopped at its time limit ($((t1 - t0)) seconds)"; exit 1; }
# the diff runs in its own bare git directory, removed afterwards, so a repository setting that
# would change the count is never read
mkrepo "$D/algo"; printf 'x\nx\nx\nx\nU\n' > "$D/algo/f.txt"; commit_paths "$D/algo" f.txt
git -C "$D/algo" config diff.algorithm patience; printf 'U\nx\nx\nx\nx\n' > "$D/algo/f.txt"
[ "$(git -C "$D/algo" diff --numstat -- f.txt | cut -f1,2)" = "$(printf '4\t4')" ] || { echo "a4: fixture setting does not change the count"; exit 1; }
mkdir "$D/gdshim"
cat > "$D/gdshim/git" <<'EOF'
#!/bin/sh
for a do if [ "$a" = diff ]; then printf '%s|%s\n' "${GIT_DIR:-}" "$("$REAL_GIT" rev-parse --is-bare-repository)" >> "$SHIM_LOG"; fi; done
exec "$REAL_GIT" "$@"
EOF
chmod +x "$D/gdshim/git"; : > "$D/gd.log"
if out=$(cd "$D/algo" && PATH="$D/gdshim:$PATH" REAL_GIT="$real_git" SHIM_LOG="$D/gd.log" "$PY" "$H/classify_changes.py" --session-repo "$D/algo" -- f.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" '"f.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a repository diff setting changed the count: $out"; exit 1; }
gd=$(cut -d'|' -f1 "$D/gd.log")
[ "$(wc -l < "$D/gd.log" | tr -d ' ')" = 1 ] && [ "$(cut -d'|' -f2 "$D/gd.log")" = true ] || { echo "a4: the diff did not run in a bare git directory: $(cat "$D/gd.log")"; exit 1; }
case "$gd" in ""|"$D/algo"*) echo "a4: the diff ran in the repository: $gd"; exit 1;; esac
[ ! -e "$gd" ] || { echo "a4: the diff's git directory was left behind: $gd"; exit 1; }
# nor does a global setting reach it: this run replaces the suite's empty global configuration
git -C "$D/algo" config --unset diff.algorithm; printf '[diff]\n\talgorithm = patience\n' > "$D/patience.gitconfig"
[ "$(GIT_CONFIG_GLOBAL="$D/patience.gitconfig" git -C "$D/algo" diff --numstat -- f.txt | cut -f1,2)" = "$(printf '4\t4')" ] || { echo "a4: fixture global setting does not change the count"; exit 1; }
if out=$(cd "$D/algo" && GIT_CONFIG_GLOBAL="$D/patience.gitconfig" "$PY" "$H/classify_changes.py" --session-repo "$D/algo" -- f.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" '"f.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a global diff setting changed the count: $out"; exit 1; }
# nor a system setting, a per-call setting, or a template directory whose config holds the setting
[ "$(cd "$D/algo" && env -u GIT_CONFIG_NOSYSTEM GIT_CONFIG_SYSTEM="$D/patience.gitconfig" git diff --numstat -- f.txt | cut -f1,2)" = "$(printf '4\t4')" ] || { echo "a4: fixture system setting does not change the count"; exit 1; }
if out=$(cd "$D/algo" && env -u GIT_CONFIG_NOSYSTEM GIT_CONFIG_SYSTEM="$D/patience.gitconfig" "$PY" "$H/classify_changes.py" --session-repo "$D/algo" -- f.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" '"f.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a system diff setting changed the count: $out"; exit 1; }
[ "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.algorithm GIT_CONFIG_VALUE_0=patience git -C "$D/algo" diff --numstat -- f.txt | cut -f1,2)" = "$(printf '4\t4')" ] || { echo "a4: fixture per-call setting does not change the count"; exit 1; }
if out=$(cd "$D/algo" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.algorithm GIT_CONFIG_VALUE_0=patience "$PY" "$H/classify_changes.py" --session-repo "$D/algo" -- f.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" '"f.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a per-call diff setting changed the count: $out"; exit 1; }
mkdir "$D/tpl"; cp "$D/patience.gitconfig" "$D/tpl/config"
GIT_TEMPLATE_DIR="$D/tpl" git init --quiet "$D/tplrepo"; git -C "$D/tplrepo" config user.email t@example.com; git -C "$D/tplrepo" config user.name t
printf 'x\nx\nx\nx\nU\n' > "$D/tplrepo/f.txt"; commit_paths "$D/tplrepo" f.txt; printf 'U\nx\nx\nx\nx\n' > "$D/tplrepo/f.txt"
[ "$(git -C "$D/tplrepo" diff --numstat -- f.txt | cut -f1,2)" = "$(printf '4\t4')" ] || { echo "a4: fixture template does not change an ordinary diff"; exit 1; }
if out=$(cd "$D/algo" && GIT_TEMPLATE_DIR="$D/tpl" "$PY" "$H/classify_changes.py" --session-repo "$D/algo" -- f.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" '"f.txt | +1 -1" in d["diff_stat"]' || { echo "a4: a template directory's diff setting changed the count: $out"; exit 1; }

# a5: replace refs in the repository never change the stat: with two candidates, a replace ref
# that maps the first candidate's blob to the second's, and one that maps the HEAD blob of a third
# to other bytes, each line still describes the approved blob and the blob in HEAD
mkrepo "$D/repl"; printf 'one\n' > "$D/repl/a.txt"; printf 'x\ny\nz\n' > "$D/repl/b.txt"; printf 'changed\n' > "$D/repl/base.txt"
ga=$(git -C "$D/repl" hash-object -w -- a.txt); gb=$(git -C "$D/repl" hash-object -w -- b.txt)
gr=$(printf 'r1\nr2\nr3\n' | git -C "$D/repl" hash-object -w --stdin); gh=$(git -C "$D/repl" rev-parse HEAD:base.txt)
git -C "$D/repl" update-ref "refs/replace/$ga" "$gb"; git -C "$D/repl" update-ref "refs/replace/$gh" "$gr"
[ "$(git -C "$D/repl" cat-file blob "$ga")" = "$(printf 'x\ny\nz')" ] && [ "$(git -C "$D/repl" cat-file blob "$gh")" = "$(printf 'r1\nr2\nr3')" ] || { echo "a5: fixture replace refs not in effect"; exit 1; }
cls "$D/repl" --session-repo "$D/repl" -- b.txt a.txt base.txt
[ "$rc" -eq 0 ] && check "$out" '"b.txt | new file, 3 lines" in d["diff_stat"] and "a.txt | new file, 1 line" in d["diff_stat"] and "base.txt | +1 -1" in d["diff_stat"]' || { echo "a5: a replace ref changed the stat: $out"; exit 1; }
want=$("$PY" -c 'import hashlib,sys; h,a,b,c=sys.argv[1:]; print(hashlib.sha256((h + "\na.txt\x00100644 " + a + "\nb.txt\x00100644 " + b + "\nbase.txt\x00100644 " + c + "\n").encode()).hexdigest())' "$(git -C "$D/repl" rev-parse HEAD)" "$ga" "$gb" "$(git -C "$D/repl" hash-object -- base.txt)")
[ "$(field "$out" patch_digest)" = "$want" ] || { echo "a5: the digest does not bind the blobs the stat read: $out"; exit 1; }

# a6: a replace ref on the HEAD tree does not hide a change: the replacement tree already holds the
# new blob, and the candidate is still a change, counted against the real HEAD blob
mkrepo "$D/rtree"; printf 'changed\n' > "$D/rtree/base.txt"
nb=$(git -C "$D/rtree" hash-object -w -- base.txt)
rt=$(printf '100644 blob %s\tbase.txt\n' "$nb" | git -C "$D/rtree" mktree)
git -C "$D/rtree" update-ref "refs/replace/$(git -C "$D/rtree" --no-replace-objects rev-parse 'HEAD^{tree}')" "$rt"
[ "$(git -C "$D/rtree" ls-tree HEAD -- base.txt | cut -f1 | cut -d' ' -f3)" = "$nb" ] || { echo "a6: fixture replace ref not in effect"; exit 1; }
cls "$D/rtree" --session-repo "$D/rtree" -- base.txt
[ "$rc" -eq 0 ] && check "$out" 'd["tree_status"] == "safe" and d["changed_candidates"] == ["base.txt"] and "base.txt | +1 -1" in d["diff_stat"]' || { echo "a6: a replaced HEAD tree hid the change: $out"; exit 1; }

# v9: a replace ref on the parent's tree does not hide an extra path from the commit check
mkrepo "$D/v9"; printf one > "$D/v9/a.txt"; printf x > "$D/v9/extra.txt"
cls "$D/v9" --session-repo "$D/v9" -- a.txt; d9=$(field "$out" patch_digest)
commit_paths "$D/v9" a.txt extra.txt
pt=$(git -C "$D/v9" --no-replace-objects rev-parse 'HEAD~1^{tree}')
rt=$(printf '100644 blob %s\tbase.txt\n100644 blob %s\textra.txt\n' "$(git -C "$D/v9" rev-parse HEAD:base.txt)" "$(git -C "$D/v9" rev-parse HEAD:extra.txt)" | git -C "$D/v9" mktree)
git -C "$D/v9" update-ref "refs/replace/$pt" "$rt"
[ "$(git -C "$D/v9" diff-tree --no-commit-id --name-only -r HEAD)" = a.txt ] || { echo "v9: fixture replace ref does not hide the extra path"; exit 1; }
cls "$D/v9" --session-repo "$D/v9" --verify-commit "$d9" -- a.txt
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and d["extra_paths"] == ["extra.txt"]' || { echo "v9: a replaced parent tree hid an extra path: $out"; exit 1; }

# v10: a graft (the legacy info/grafts file) that gives the commit a parent already holding the extra
# path does not hide it: the commit check reads the parent the commit object records
mkrepo "$D/v10"; git -C "$D/v10" config advice.graftFileDeprecated false
printf x > "$D/v10/extra.txt"; commit_paths "$D/v10" extra.txt; gq=$(git -C "$D/v10" rev-parse HEAD)
git -C "$D/v10" reset --quiet --hard HEAD~1; gp=$(git -C "$D/v10" rev-parse HEAD)
printf one > "$D/v10/a.txt"; printf x > "$D/v10/extra.txt"
cls "$D/v10" --session-repo "$D/v10" -- a.txt; d10=$(field "$out" patch_digest)
commit_paths "$D/v10" a.txt extra.txt
printf '%s %s\n' "$(git -C "$D/v10" rev-parse HEAD)" "$gq" > "$D/v10/.git/info/grafts"
# a git that no longer reads info/grafts has nothing to hide, so the case runs only where it does
if [ "$(git -C "$D/v10" diff-tree --no-commit-id --name-only -r HEAD)" = a.txt ]; then
  cls "$D/v10" --session-repo "$D/v10" --verify-commit "$d10" -- a.txt
  [ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and d["extra_paths"] == ["extra.txt"] and d["parent"] == "'"$gp"'"' || { echo "v10: a graft hid an extra path or changed the parent: $out"; exit 1; }
fi

# v8: a committed file-to-directory change at an approved path is a mismatch with the extra path listed
mkrepo "$D/v8"; printf r > "$D/v8/report"
cls "$D/v8" --session-repo "$D/v8" -- report; d8=$(field "$out" patch_digest)
"$PY" -c 'import os,sys; os.remove(sys.argv[1]); os.mkdir(sys.argv[1]); open(sys.argv[1] + "/extra.txt", "w").write("x")' "$D/v8/report"
commit_paths "$D/v8" report/extra.txt
cls "$D/v8" --session-repo "$D/v8" --verify-commit "$d8" -- report
[ "$rc" -eq 1 ] && check "$out" 'd["commit_check"] == "mismatch" and d["extra_paths"] == ["report/extra.txt"] and d["commit"]' || { echo "v8: type change not a mismatch: $out"; exit 1; }

# i3: a failing inventory leaves the verdict alone and says so
mkdir "$D/stshim"; real_git=$(command -v git)
printf '#!/bin/sh\nfor a do [ "$a" = status ] && exit 128; done\nexec %s "$@"\n' "$real_git" > "$D/stshim/git"; chmod +x "$D/stshim/git"
mkrepo "$D/inv"; printf a > "$D/inv/app.txt"
if out=$(cd "$D/inv" && PATH="$D/stshim:$PATH" "$PY" "$H/classify_changes.py" --session-repo "$D/inv" -- app.txt); then rc=0; else rc=$?; fi
[ "$rc" -eq 0 ] && check "$out" 'd["tree_status"] == "safe" and "other changes could not be listed" in d["warnings"]' || { echo "i3: inventory failure changed the verdict: $out"; exit 1; }

# i4: an ignored, never-staged .env keeps its name block; base.txt/../app.txt is not a single file
mkrepo "$D/ign2"; printf '.env\n' > "$D/ign2/.gitignore"; printf 'K=v' > "$D/ign2/.env"; printf a > "$D/ign2/app.txt"
cls "$D/ign2" --session-repo "$D/ign2" -- .env
check "$out" 'd["tree_status"] == "blocked" and d["block_reasons"][".env"] == "name matches .env"' || { echo "i4: ignored .env lost its block: $out"; exit 1; }
cls "$D/ign2" --session-repo "$D/ign2" -- base.txt/../app.txt
[ "$rc" -eq 1 ] && check "$out" '"not a single file" in d["reason"]' || { echo "i4: base.txt/../app.txt accepted: $out"; exit 1; }
# a directory that cannot be searched cannot be passed through by '..' (a superuser can search it)
if [ "$(id -u)" -ne 0 ]; then
  mkdir "$D/ign2/sealed"; chmod 000 "$D/ign2/sealed"
  cls "$D/ign2" --session-repo "$D/ign2" -- sealed/../app.txt
  chmod 755 "$D/ign2/sealed"
  [ "$rc" -eq 1 ] && check "$out" '"not a single file" in d["reason"]' || { echo "i4: sealed/../app.txt accepted: $out"; exit 1; }
fi

echo ok
