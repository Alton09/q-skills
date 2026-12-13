# Plan Review, E2E & Auto-fix (Step 8)

Referenced from `SKILL.md` Step 8. Runs ONLY after every phase is implemented under Step 7's
rule: its gate passed, all non-`[e2e]` criteria and the task lines they complete are ticked.
Deferred `[e2e]` criteria and the task lines they hold open may remain unticked.
If the plan hard-stopped or any phase is BLOCKED/HALTED, skip review and E2E
and state the reason in the report. Disable review with `implementPlan.review.enabled: false`;
skip it when the `skills.review` skill is absent. Disable E2E with
`implementPlan.e2e.enabled: false`; skip it when the `skills.e2e` skill is absent. E2E runs alone when review is skipped. Review runs alone when E2E is skipped.

This step mirrors Step 5's delegation discipline. The review sub-agent judges the diff.
The E2E sub-agent runs device checks. One cheaper fix agent handles both result sets. The
orchestrator holds only the findings list and compact E2E hand-back. It never ingests the
raw diff or verbatim E2E failures.

## 8a. Fan out review and E2E

Both targets always come from the router, per `references/routing.md` § "Calling the
router", with `--project-dir <run-root>` (the repo root the run started from). Call
`--role review`, adding `--exclude-executor codex` when any phase or fix spawn record in this
run used a `codex:*` target, and `--exclude-executor devin` when any used `devin:*`; call
`--role e2e` separately. Each `target` is an `executor:model` address.
On `target: null` or a router failure (non-zero exit, empty stdout, non-JSON), use that role's
first target from `config.py defaults` (§ "Fail-safe"). SKILL.md § "Reviewer diversity"
applies to the routed review target: a codex reviewer never checks a `codex:*`
implementer, and a devin reviewer never checks a `devin:*` implementer. If either routed
reviewer still would, refuse it with the family-diversity
error and do not spawn the review.
When enabled, spawn ONE review sub-agent and ONE E2E sub-agent together on the same `HEAD`.
Use the executor registry and background spawn contract for each. Both share the worktree
and the Step 5 concurrent-worker limit. Apply each executor's runaway guard: the review uses its
resolved tier budget; E2E uses `implementPlan.e2e.timeBudget` and `implementPlan.e2e.tokenCeiling`. Record the spawn
time for E2E. Wait for both enabled workers before 8b, even when one finishes much earlier.

Review payload:

- Integration worktree path + the base ref. Phases commit to the integration branch (5a.2)
  but nothing is pushed, so there is no GitHub PR — instruct it to review the **cumulative diff
  of the whole plan**: `git -C <integration> diff <base>...HEAD` — the local committed diff,
  not a PR. (This diff is non-empty precisely because phases commit; uncommitted work would be
  invisible here.)
- Invoke the project's review skill (`skills.review`, default `/code-review`) on that diff. It
  must be **non-interactive and read-only**. It must not build, test, or write files. Running
  headless, an interactive review skill like `/pr-review` would stall. A build or test also
  contends with E2E for the Gradle lock. If a consumer review skill builds, disable review
  or E2E, or give E2E its own build directory.
- Required return format: a **structured findings list only** — each item is `severity`,
  `file:line`, one-line problem, suggested fix. No narrative, no diff echo.
- **Confirm the resolved target before the findings.** A review skill may resolve its own
  scope from the ambient git state instead of the assigned one, silently. Measured
  2026-09-19 (MenuLens session `21163bb7`): `/code-review high`, spawned from a review agent
  whose prompt named the integration worktree and `main...HEAD`, ran in the *main checkout*
  and reviewed the previous commit there; all four findings were about an unrelated change.
  Require the reviewer to open its return with the absolute repo path and the
  `<base>...<head>` range it actually reviewed, and to check both against the assigned
  worktree. On a mismatch it discards those findings, re-runs the review scoped explicitly
  to the assigned diff, and says so. A findings list that arrives without that line is not
  trusted: re-run the review before triage.

The orchestrator keeps the findings list (small); it does not read the diff itself.

E2E payload:

- Absolute integration worktree path.
- Every `[e2e]` acceptance criterion from the Step 1 extract, verbatim with its phase. An
  empty list still runs the normal suite.
- The contract in `references/e2e.md`. The worker writes no code and returns only its
  required hand-back.
- A codex E2E worker (a `codex:*` `routing.e2e` target) gets the reserved-device steps from
  `references/executors.md` § codex. Under `implementPlan.e2e.codexDeviceMode: "off"` it
  falls back to `claude:sonnet`; say so on the report's E2E worker line.

For a foreign E2E executor, name the `skills.e2e` skill by the path that executor can read, as in
5a.2 § 3. Alongside the five-field verdict, require a sibling proof-of-reading field: one
verbatim line from that skill's first heading and the heading of the section it acted on. A
missing quote is a failed hand-back.

Before accepting `status: pass`, check in one Bash call that `evidence` exists, is non-empty,
and its timestamp is newer than the E2E spawn time. A missing, empty, or stale path is a
failed hand-back, not a pass: record it as `status: fail` with `failed: failed hand-back`, and
list that value in the E2E Status. This proof guards foreign workers that skip device work.
An `env-error` means E2E did not run. It does not block the review path, never enters the fix
queue, and does not stop Step 9 from opening the PR.

If one worker hits its runaway guard, stop and report only that worker as `not finished`.
The other worker's result still counts. Do not re-run the stopped worker automatically in
that round. Wait for the other worker before continuing. A Step 8 runaway does not enter
the Step 6 opus rescue; it is an open result for the user.

**Foreign review executors (`pi`, `codex`, `devin`).** A foreign reviewer cannot invoke the `skills.review` skill
(no `Skill` tool). Give it a written review handoff instead: the diff command above, the
project's architecture skill named by path (5a.2 § 3), the review scope (correctness,
behavior changes, build/packaging, architecture-rule violations; no style), and the findings
format above. Tell it not to modify files. Record in the report that the review ran from a
handoff, not from `skills.review` — it is not a like-for-like substitute.

- **`pi`** → the 5a.3 pi spawn contract with the review handoff.
- **`devin`** → the `references/executors.md` § devin spawn template in the integration
  worktree, with `--prompt-file <review-handoff-file>` and `review` as the scratch stem.
  Take findings from the final answer in `<scratch>/review.out`, in the existing findings
  format above, including the confirmed path and diff range. Token accounting is unavailable.
- **`codex`** → `codex exec`, **not** `codex exec review`. The native command cannot take
  instructions together with `--base` (`error: the argument '--base <BRANCH>' cannot be used
  with '[PROMPT]'`) and reports zero token usage. Spawn:
  ```bash
  cd <integration> && { setsid timeout -k <grace> <budget-plus-5-min-secs> codex exec --json \
    -m <model part of the review target> -s read-only \
    --output-schema <scratch>/review-schema.json -o <scratch>/review.json \
    "$(cat <review-handoff-file>)" </dev/null > <scratch>/review.jsonl \
    2> <scratch>/review.err & pid=$!; echo $pid > <scratch>/review.pid
    <space> mirror --label 'codex:<run>/review' --pid $pid --format codex --cwd <integration> \
      --file <scratch>/review.jsonl --err <scratch>/review.err >/dev/null 2>&1
    wait $pid; rc=$?; <space> close --if-idle --label 'codex:<run>/review' >/dev/null 2>&1; (exit $rc); }
  ```
  `<space>` and the label follow `references/executors.md` § "Herdr spaces".
  Run this with `Bash(run_in_background: true)`. The schema requires top-level `repo_path`
  (absolute path), `range` (`<base>...<head>`), and `summary`, plus a `findings` array whose
  items require `severity` (`critical|high|medium|low`), `category`, `file`, `line`, `title`
  and `detail`. For schema output, the scope check above reads `repo_path` and `range`;
  absent or mismatched fields make the findings untrusted and require a re-run. Stop and
  token accounting follow `references/runaway-guard.md` for codex.

## 8b. Triage findings and failures

Split findings at `implementPlan.review.autofixSeverity` (default: high / correctness and above):

- **At/above threshold** → auto-fix queue (8c).
- **Below threshold** (nits, style, subjective, out-of-scope / pre-existing) → DO NOT
  touch. Collect them for the report (Step 10). Auto-fixing a reviewer's opinion churns good
  code — leave that call to the user. The orchestrator never edits code for any finding.
  If the user later wants a below-threshold finding fixed, a fresh session delegates it to a
  light-tier fix sub-agent resolved on the active executor under §8c's same two-tier verify
  contract (warm self-verify bounded by `selfVerifyLimit`, then an independent gate-verify);
  it is never an orchestrator edit.

Add failed E2E names to the auto-fix queue with the `evidence` path. Do not add flaky names,
`env-error`, a failed hand-back, or a stopped E2E worker. If the combined queue is empty,
skip to 8d.

## 8c. Delegate the fixes (phase tiers, sequential in integration)

Review findings and E2E failures can share files, so fixes run **in the integration worktree,
not in parallel**. Bundle the whole combined queue into ONE fix pass per round:

1. Classify complexity across its findings → light (mechanical) or standard (needs
   inference); use the max across the bundle. Resolve that tier exactly like a phase worker
   (Step 5a.2), including its executor: route it with
   `--role phase --tier <tier> --project-dir <run-root>` (a fresh quota read per fix spawn),
   adding `--exclude-executor codex` when every `routing.review` target is codex, or
   `--exclude-executor devin` when every review target is devin; on
   `target: null` or a router failure, use that tier's first shipped target.
2. Spawn ONE fix sub-agent (background; 5b guard) in the integration worktree. Payload: the
   verbatim at-threshold review findings, the E2E failed names, and the `evidence` path. The
   fix agent reads verbatim failures from `evidence`; the orchestrator never does. Include
   the shared context from `references/phase-execution.md` § "5a.2 Per-phase handoff payload".
   Include the **same two-tier verify and commit contract as Step 5** — after fixing, run `/verify`
   and iterate while warm, bounded by `selfVerifyLimit`; commit on pass; report whether a
   commit was made and `unplanned_decisions`: a list of `{decision, why}` for each choice the
   plan text did not specify or that departs from it, or `none`.
3. On return, the orchestrator runs the authoritative gate-verify (Step 6) on the
   integration worktree — one independent confirmation for the combined pass, exactly as
   for a phase. Do not run a gate per source.
4. Gate fail → report the open result and stop this combined loop. If the fix committed,
   re-run enabled E2E on that `HEAD` before reporting, so the reported E2E result is not
   from before the commit. Do not use the Step 6 opus rescue for a Step 8 failure.

## 8d. Bounded re-run

A fix can introduce new issues or only partly address a finding. After a fix commit passes
the gate, start the next round: re-spawn only the still-enabled review and E2E workers on the
new `HEAD`. An E2E result from before that commit feeds only the fix pass and never the final
report. If the fix pass commits nothing, keep the last E2E result and re-review only when
review is still enabled and another round is needed; do not re-run E2E.

If E2E alone remains failed and the fix pass commits nothing, stop: keep the last E2E result,
list its open failed names in the report, and do not wait for another 8a or 8c.

Cap the whole combined loop at `implementPlan.review.maxRounds` (default 2). Stop when the cap is hit or
a round has no at-threshold findings or E2E failures. At the cap, keep the branch and list
open findings and failed names in the report. The report shows only the last E2E run on the
code that ships. Never loop review/E2E↔fix unbounded.

When the loop settles, use only the final E2E result on the code that ships. On `status: pass`,
tick the deferred `[e2e]` criteria and the task lines they complete in the Step 7 plan-state
copy. Follow Step 7's commit and which-copy rules.

When E2E is skipped or returns `env-error`, delegate one independent post-loop gate for any
remaining `[e2e]` criteria. Resolve its target like the Step 6 gate: call the router with
`--role gateVerify --project-dir <run-root>` and use Step 6's fallback on `target: null`. Use Step 6's executor and device handoff rules.
Pass the integration worktree path and every remaining `[e2e]` criterion verbatim with its
phase. Name these criteria as checks the gate must perform. It writes no code and returns
only `status: pass|fail` and `errors: none|<verbatim errors>`.

On `status: pass`, tick all these criteria and the task lines they complete under Step 7's
commit and which-copy rules. On fail, leave them unticked, list them in the report, and do
not enter the fix loop.
