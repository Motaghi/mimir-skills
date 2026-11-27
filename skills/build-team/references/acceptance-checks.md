# Acceptance checks

build-team relies on four small checks and one file format. The skill does not ship them. This file specifies each as a plain contract, so you can write them in any language or use your test runner's own features. All of them are read-only: they report, and the PM (project manager) decides.

Conventions used below:

- A criterion ID (identifier) is `AC-` plus digits, for example `AC-07`.
- A criterion is defined in one of two forms, and only inside a section whose heading contains `Acceptance criteria` or begins with `Amendment`. Line form: a line that starts with the ID, after an optional list marker, heading marks or markdown emphasis, for example `**AC-07. ...**`. Table form: a table row whose first cell is exactly the ID, in a table whose header cells are `ID`, `Given`, `When` and `Then` in that order; such a row is also an example row of that criterion. Any other mention of an ID, in prose or in a table with other headers such as a traceability table, defines nothing. Subsections of such a section are inside it. A line inside a fenced code block defines nothing. A line in line form or a row in table form outside these sections is a readiness failure, reported with its line number, never ignored. The spec readiness check and the criterion-tag check compute the criterion set with this same rule.
- Every check prints one problem per line on stderr, prints nothing on stdout when it passes, and uses these exit codes: 0 pass, 1 one or more problems found, 2 bad usage or an unreadable input. An unreadable input is never a pass.
- "The suite" means the frozen acceptance test files, the driver and the stub that the test author wrote. "The test command" is the project's own command that runs them.

## Run manifest (the format the other checks read)

A run manifest is a JSON (JavaScript Object Notation) file written by the test run itself, never assembled from the test source. Its purpose is that tags and outcomes come from what ran.

Input: nothing but the test run. A small plugin or reporter for your test runner writes the file when the run ends. The PM deletes the manifest path before every run, so a leftover file from an earlier run can never be read as a result.

Output, one JSON object:

```json
{
  "schema": 1,
  "runner_exit": 0,
  "complete": true,
  "tests": [
    {
      "name": "tests/test_export.py::test_exit_code_on_empty_input",
      "tags": ["AC-03"],
      "outcome": "passed",
      "failure_kind": null
    }
  ]
}
```

- `name`: the test name exactly as the runner's own report writes it.
- `tags`: the criterion IDs (identifiers) the test carries. In Python with pytest, a marker such as `@pytest.mark.ac("AC-03")` with one or more IDs. In any other language, the literal text `[AC-03]` in the test title, which the reporter extracts. Two forms only.
- `outcome`: one of `passed`, `failed`, `skipped`, `error`. `error` means the test's setup, collection or teardown failed: the test body never started (setup failure, collection failure), or a fixture teardown failed after the body ran. The reporter writes such a test as `error` whatever its body did, never as `passed` or `failed`; `failed` is only for a failure inside the test body when setup and teardown succeeded.
- `failure_kind`: for a failed test, `assertion` when the failure came from an assertion inside the test body, and `other` for any other failure inside the body (an exception raised by the code under test, a helper that forces a failure). `null` for tests that did not fail, `error` included.
- `complete`: true only when the runner reached the end of the whole selection. Run the test command directly, with no stop-at-first-failure option, or this will be false.
- `runner_exit`: the test runner's own process exit code. In a real run, a non-zero runner exit is a failed gate whatever the manifest says, because a crash can leave a tidy-looking manifest. In a stub run, a non-zero runner exit is expected, and the stub-fail check decides from the outcomes.

Exit codes of the reporter: it does not change the runner's exit code.

## 1. Spec readiness check

Question: is the spec ready for a test author?

Input: the path of the spec file.

It passes (exit 0) when all of these hold:

1. The spec has a primary section headed `Acceptance criteria` (any heading level): a heading that contains `Acceptance criteria` and does not begin with `Amendment`. Criterion recognition (see conventions) also accepts sections whose heading begins with `Amendment`, but such a section does not meet this item.
2. The spec has a `stakes` field, in the frontmatter or as a line `stakes: high` or `stakes: low`, with exactly one of those two values.
3. At least one criterion is defined (see conventions).
4. Every criterion has at least one example row: a table row or list item with a Given, a When and a Then.
5. No criterion ID is defined twice, except that a definition inside an `Amendment` section replaces any earlier one: the latest definition in document order wins and is not a duplicate.

Each failure prints one line such as `spec: AC-04 has no example row`. Exit 1 on any failure.

## 2. Stub-fail check

Question: does the suite fail for the right reason when nothing is implemented?

Input: a run manifest from a run of the whole suite against the stub (the driver reads an environment variable such as `ACCEPTANCE_TARGET=stub` and sends every call into the implementation to the stub, which returns empty results), and the allowed-pass file.

It passes (exit 0) when:

1. `complete` is true and `runner_exit` is non-zero (the suite as a whole fails against the stub).
2. At least one test has outcome `failed` with `failure_kind` equal to `assertion`.
3. Every test with outcome `failed` has `failure_kind` equal to `assertion`, and no test has outcome `error`. A test that failed for another reason, or has outcome `error`, does not count as failing for the right reason and is reported. Any `error` outcome fails the check, even when an assertion failure is also present, in another test or in the same test's body before its teardown failed.
4. No test has outcome `skipped`. A skipped test is reported and cannot be allowed.
5. Every test with outcome `passed` appears in the allowed-pass file.

When the run report gives no evidence of which runner ran, the check reports the run as unverifiable (exit 1), never a pass; see section 6.

Allowed-pass file format: plain text that lists passing tests only, one line per test, the test name exactly as the runner's report writes it, one tab character, then a reason. A single test may pass against the stub only when its signed example expects exactly the empty result the stub gives (for example exit code 0 with empty output). The file may be empty, and an empty file means no test is allowed to pass. A line without a tab or with an empty reason is a problem. A listed name that did not pass is also reported, so the file cannot go stale.

Anything else that passes goes back to the test author to gain a control drawn from another example of the same criterion. Nobody changes an expected value to make a test fail.

## 3. Assertion-diff check

Question: did anyone change the frozen suite after the freeze?

Input: the freeze commit (or tag) and the list of frozen suite paths, plus an optional list of paths that may change (the driver file).

It compares the working tree, including uncommitted and untracked files, against the freeze commit. It passes when no frozen suite file was modified, deleted or added, apart from the allowed paths. The driver may change because it holds the boundary calls that the implementation renames. Changing an expected value in a test, an assertion, a tag or the allowed-pass file is always a failure. It prints one line per offending path. Exit 1 when any is found, 2 when the freeze commit does not exist.

## 4. Criterion-tag check

Question: is every criterion covered by a test that actually ran?

Input: the spec, one or more run manifests from the real run being gated, and an optional parked list (a text file, one criterion ID per line, each with a reason after a tab).

A real gate credits only manifests from the real run. The stub run is checked separately, by the stub-fail check before the freeze, and its manifest never counts as coverage.

It passes when every criterion defined in the spec is either parked, or tagged on at least one test with outcome `passed` or `failed` in some manifest, that is, a test whose body ran with no setup, collection or teardown failure. A test with outcome `error` or `skipped` does not cover a criterion. That holds even when the body of an `error` test ran before its teardown failed. A criterion that is not parked and has no tagged test, or whose only tagged tests were skipped or ended in `error`, is reported. A tag that names an ID the spec does not define is also reported. A parked criterion is exempt from coverage and must have no tagged test in any manifest, so a weaker stand-in test cannot make it look covered. The one exception is a test that also carries a live criterion's tag: it stays selected for that criterion and never counts for the parked one (section 5). Every manifest must have `complete: true`, otherwise the check exits 2. When the run report gives no evidence of which runner ran, the check reports the run as unverifiable (exit 1), never a pass; see section 6.

## 5. Putting the checks into the loop

- The PM runs the spec readiness check before any work starts.
- The test author runs the suite against the stub and the PM runs the stub-fail check before the freeze.
- On every diff the PM runs the assertion-diff check and the criterion-tag check. The manifest path is deleted first, the suite runs with the manifest reporter, and a non-zero runner exit on the real run is a failed gate.
- Parked criteria (spec gaps found by the test author, or an owner ruling) go into the parked list and into the build report. When a criterion is parked after the freeze, its frozen tests are deselected from every gate run, never skipped and never edited. A frozen test that also covers a live criterion stays selected for it, and the PM asks the owner before parking a criterion that shares a test this way.

## 6. Known bypasses and positive controls

These cases come from the reviews of one earlier build. They are examples found so far, not a complete list, and several are specific to one test runner. Test outcomes, skips included, come from the run report, never from reading the test source. Parked tests are deselected, never skipped.

### Must reject

1. Runner detection that trusts a name the suite controls, such as a renamed report suite (`junit_suite_name`).
2. A suite where every test passes and every pass is on the allowed list, so nothing fails by assertion.
3. A skip written as an always-true condition, such as `skipif(True)`.
4. Parametrised cases that all carry a skip mark, so the test collects but never runs.
5. A module-level skip mark that is rebound, such as reassigning `pytestmark`.
6. A JavaScript test skipped through a chained form such as `describe.skip.each`.
7. A diff parser that reads `---` or `+++` inside a hunk as a file header and loses a frozen-file edit.
8. A report path that is a directory or unreadable, which must stop the check with a usage error, never a pass.
9. A line separator other than newline, such as U+2028 or a form feed, inside a changed line, used to hide an edit from the diff parser.
10. A shell wrapper around the test runner that hides which runner ran and how tests failed.
11. A hunk header that claims more lines than the hunk holds, so the parser swallows the next file's headers and hides a frozen-file edit.
12. A skip-mark list multiplied in place by one, `pytestmark *= 1`, which keeps the skip that a static reading may think was cleared.
13. A skip mark appended to the list, `pytestmark.append(pytest.mark.skip(...))`.
14. A regular-expression literal containing `)` inside a JavaScript `describe.skip` block, which ends a static skipped range early.
15. A regular-expression literal right after the closing parenthesis of `if (...)` inside a `describe.skip` block, with the same effect.

### Positive controls

In these cases the test body runs, and the check must count the test as run.

1. A skip condition that only looks true, such as `skipif(not "False")`, whose value is false.
2. A skip-mark list emptied in place, such as `pytestmark *= 0`.
3. A diff with an empty line inside a hunk, as editors that strip trailing whitespace produce: it is a context line, not a malformed diff.
4. A report from another test runner whose suite happens to be named `pytest`, which must not switch on pytest-specific rules without other evidence of pytest.

### Known limit

A run hidden behind a wrapper, with a renamed suite and no tracebacks (`--tb=no` in pytest), leaves no evidence of which runner ran. A check that cannot verify the runner must fail the run as unverifiable, never pass it.
