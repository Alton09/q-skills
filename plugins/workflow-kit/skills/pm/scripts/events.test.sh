#!/usr/bin/env bash
# Hermetic tests for events.py. Stubs ensure no GitHub, Claude, or notifications run for real.
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/events.py"
command -v jq >/dev/null 2>&1 || { echo "jq is required" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/bin" "$tmp/repo" "$tmp/vault/Features/alpha/items"
export PATH="$tmp/bin:$PATH"
export GH_BODY='{"headRefName":"feat/alpha","body":""}'

cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$GH_BODY"
EOF
# Stub only `git worktree list`; the sync case needs real git for everything else.
REAL_GIT=$(command -v git)
export REAL_GIT
cat >"$tmp/bin/git" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" worktree list "*) printf 'worktree %s\nbranch refs/heads/feat/alpha\n\n' "${WORKTREE_FIXTURE:-/tmp/worktree}" ;;
  *) exec "$REAL_GIT" "$@" ;;
esac
EOF
cat >"$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${CLAUDE_AGENTS:-[] }"
[ -z "${CLAUDE_AGENTS_MARKER:-}" ] || touch "$CLAUDE_AGENTS_MARKER"
exit "${CLAUDE_AGENTS_RC:-0}"
EOF
chmod +x "$tmp/bin/gh" "$tmp/bin/git" "$tmp/bin/claude"

n=0 out=
fail() { echo "FAIL case $n: $1" >&2; [ -n "$out" ] && echo "  output: $out" >&2; exit 1; }
pass() { echo "ok $n"; }
expect() { actual=$(jq -c "$1" <<<"$out") || fail "not JSON"; [ "$actual" = "$2" ] || fail "$1 = $actual, expected $2"; }
run() { out=$(python3 "$script" "$@"); rc=$?; [ "$rc" -eq 0 ] || fail "exit $rc"; }
# Repeat completed events as the lead would, asserting no item/log/note churn.
run_twice() {
  run "$@"
  local first_out=$out
  cp "$item" "$tmp/item-before"
  cp "$tmp/vault/Features/alpha/log.md" "$tmp/log-before"
  run "$@"
  expect .push null; expect .synced false
  cmp -s "$item" "$tmp/item-before" || fail 'duplicate changed item or notes'
  cmp -s "$tmp/vault/Features/alpha/log.md" "$tmp/log-before" || fail 'duplicate appended log'
  out=$first_out
}
new_item() { local slug=$1 kind=${2:-implement}; cat >"$tmp/vault/Features/alpha/items/$slug.md" <<EOF
---
slug: $slug
title: $slug
stage: implement
status: running
worker: alpha-$slug
workerKind: $kind
notified: []
---
EOF
printf '%s\n' "$tmp/vault/Features/alpha/items/$slug.md"; }
item=$(new_item plan)

# 1. feature-plan done mapping.
n=1
run_twice worker-event --item "$item" --line 'feature-plan: done plans/alpha.md' --no-sync
expect .event '"plan-done"'; expect .push '"[alpha] plan-done — plans/alpha.md"'
expect .synced false
grep -Fq 'stage: plan' "$item" || fail 'plan stage'; grep -Fq 'plan: plans/alpha.md' "$item" || fail 'plan path'
pass

# 2. implementation PR mapping, worktree discovery, and two unplanned decisions.
n=2
item=$(new_item impl)
export WORKTREE_FIXTURE="$tmp/wt-alpha"
export GH_BODY='{"headRefName":"feat/alpha","body":"### Unplanned Decisions\n- chose one\n- chose two\n\n### Other\ntext"}'
run_twice worker-event --item "$item" --repo "$tmp/repo" --line 'implement-plan: done alpha https://example.invalid/pr/1' --no-sync
expect .event null; expect .push null
grep -Fq 'stage: pr' "$item" || fail 'pr stage'; grep -Fq 'worktree: '"$tmp/wt-alpha" "$item" || fail 'worktree'
grep -Fq 'unplanned: 2' "$item" || fail 'unplanned two'
pass

# 3. - None counts as zero.
n=3
item=$(new_item none)
export GH_BODY='{"headRefName":"feat/alpha","body":"### Unplanned Decisions\n- None\n"}'
run_twice worker-event --item "$item" --repo "$tmp/repo" --line 'implement-plan: done alpha https://example.invalid/pr/2' --no-sync
grep -Fq 'unplanned: 0' "$item" || fail 'unplanned none'
pass

# 4. pr-skipped maps to stuck and sends stuck.
n=4
item=$(new_item skipped)
run_twice worker-event --item "$item" --line 'implement-plan: done alpha pr-skipped' --no-sync
expect .event '"stuck"'; grep -Fq 'status: stuck' "$item" || fail 'not stuck'
pass

# 5. stopped supports both documented unknown spellings.
n=5
item=$(new_item stopped)
run_twice worker-event --item "$item" --line 'implement-plan: stopped <unknown> pre-flight' --no-sync
expect .event '"stuck"'; grep -Fq 'pre-flight' "$item" || fail 'phase note'
item=$(new_item stoppedliteral)
run_twice worker-event --item "$item" --line 'implement-plan: stopped unknown step-9' --no-sync
expect .event '"stuck"'
item=$(new_item namedphase)
run_twice worker-event --item "$item" --line 'implement-plan: stopped alpha Phase 2' --no-sync
expect .event '"stuck"'; grep -Fq 'Phase 2' "$item" || fail 'named phase note'
pass

# 6. address-pr comments increments a round and notifies.
n=6
item=$(new_item comments comments)
run_twice worker-event --item "$item" --line 'address-pr: done #12 abcdef' --no-sync
expect .event '"fix-pushed-1"'; grep -Fq 'round: 1' "$item" || fail 'round'
pass

# 7. address-pr ci and sync are logged only; no-push records a note.
n=7
item=$(new_item ci ci)
run_twice worker-event --item "$item" --line 'address-pr: done #12 abcdef' --no-sync
expect .event null
item=$(new_item sync sync)
run_twice worker-event --item "$item" --line 'address-pr: done #12 abcdef' --no-sync
expect .event null
item=$(new_item nopush comments)
run_twice worker-event --item "$item" --line 'address-pr: done #12 no-push' --no-sync
expect .event null; grep -Fq 'without a push' "$item" || fail 'no-push note'
pass

# 8. needs input finds Question, includes attach, and deduplicates the same block.
n=8
item=$(new_item pause)
block=$'address-pr: needs input #12\nQuestion: Keep the old API?\nOptions:\n1. Yes'
run worker-event --item "$item" --line "$block" --no-sync
expect .event '"paused-#12"'; expect .push '"[alpha] paused-#12 — Keep the old API?; claude attach alpha-pause"'
run worker-event --item "$item" --line "$block" --no-sync
expect .push null
pass

# 9. last-reply reads the fixture transcript and extracts its final status line.
n=9
slug=$(realpath "$tmp/repo" | sed 's#[/.]#-#g')
mkdir -p "$HOME/.claude/projects/$slug"
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}' '{"type":"assistant","message":{"content":[{"type":"text","text":"finished\nfeature-plan: done /plans/a.md"}]}}' >"$HOME/.claude/projects/$slug/s1.jsonl"
run last-reply --session s1 --cwd "$tmp/repo"
expect .line '"feature-plan: done /plans/a.md"'; expect '.reply | contains("feature-plan: done /plans/a.md")' true
pass

# 10. agents preserves status, state, and waitingFor from the Claude stub.
n=10
export CLAUDE_AGENTS='[{"name":"alpha","status":"idle","state":"done","waitingFor":null}]'
run agents
expect '.byName.alpha.status' '"idle"'
pass

# 11. A changed question on the same paused PR is recorded and delivered.
n=11
item=$(new_item changedpause)
block=$'address-pr: needs input #12\nQuestion: Keep the old API?'
run worker-event --item "$item" --line "$block" --no-sync
block=$'address-pr: needs input #12\nQuestion: Remove the old API?'
run worker-event --item "$item" --line "$block" --no-sync
expect '.push != null' true
grep -Fq 'question: Remove the old API?' "$item" || fail 'stale question'
run worker-event --item "$item" --line "$block" --no-sync
expect .push null
pass

# 12. Follow workers.md resume/relaunch bookkeeping, then reuse the same pause ID.
n=12
python3 "$here/dossier.py" item set "$item" status=running question= 'notified=[]' >/dev/null
run worker-event --item "$item" --line "$block" --no-sync
expect '.push != null' true
grep -Fq 'status: paused' "$item" || fail 'second pause not recorded'
run worker-event --item "$item" --line "$block" --no-sync
expect .push null
pass

# 13. A stuck event notifies again after relaunch, even with the same stop line.
n=13
item=$(new_item relaunched)
run_twice worker-event --item "$item" --line 'implement-plan: stopped alpha Phase 2' --no-sync
expect '.push != null' true
python3 "$here/dossier.py" item set "$item" status=running question= 'notified=[]' >/dev/null
run_twice worker-event --item "$item" --line 'implement-plan: stopped alpha Phase 2' --no-sync
expect '.push != null' true
pass

# 14. last-reply retains the full pause block so the lead can recover an unrecorded pause.
n=14
block=$'implement-plan: needs input alpha\nQuestion: Keep the old API?\nOptions:\n1. Yes\n2. No'
jq -nc --arg text "$block" '{type:"assistant",message:{content:[{type:"text",text:("Guard stopped work.\n" + $text)}]}}' >>"$HOME/.claude/projects/$slug/s1.jsonl"
run last-reply --session s1 --cwd "$tmp/repo"
expect .line "$(jq -nc --arg block "$block" '$block')"
expect .reply "$(jq -nc --arg block "$block" '"Guard stopped work.\n" + $block')"
recovered=$(jq -r .line <<<"$out")
item=$(new_item recoveredpause)
run_twice worker-event --item "$item" --line "$recovered" --no-sync
expect .event '"paused-alpha"'; expect '.push != null' true
grep -Fq 'status: paused' "$item" || fail 'pause not recovered'
grep -Fq 'question: Keep the old API?' "$item" || fail 'question not recovered'
pass

# 15. A header-only repeat of a recorded pause does not write, sync, or notify.
n=15
cp "$item" "$tmp/item-before"
cp "$tmp/vault/Features/alpha/log.md" "$tmp/log-before"
run worker-event --item "$item" --line 'implement-plan: needs input alpha'
expect .event '"paused-alpha"'; expect .push null; expect .synced false
cmp -s "$item" "$tmp/item-before" || fail 'header repeat changed item'
cmp -s "$tmp/vault/Features/alpha/log.md" "$tmp/log-before" || fail 'header repeat appended log'
pass

# 16. An unrecorded pause still requires its question before changing state.
n=16
item=$(new_item missingquestion)
cp "$item" "$tmp/item-before"
cp "$tmp/vault/Features/alpha/log.md" "$tmp/log-before"
out=$(python3 "$script" worker-event --item "$item" --line 'implement-plan: needs input alpha' --no-sync 2>"$tmp/error")
rc=$?
[ "$rc" -eq 2 ] || fail "exit $rc, expected 2"
grep -Fq 'needs input block has no Question: line' "$tmp/error" || fail 'missing question diagnostic'
cmp -s "$item" "$tmp/item-before" || fail 'invalid header changed item'
cmp -s "$tmp/vault/Features/alpha/log.md" "$tmp/log-before" || fail 'invalid header appended log'
pass

# 17. --line-file - reads a heredoc block literally; shell syntax in the question never runs.
n=17
item=$(new_item heredoc)
out=$(cd "$tmp" && python3 "$script" worker-event --item "$item" --line-file - --no-sync <<'PM_EVENT'
address-pr: needs input #14
Question: Keep `legacy()` and "$(touch pwned)"?
Options:
1. Yes
PM_EVENT
) || fail "heredoc exit $?"
expect .event '"paused-#14"'
[ ! -e "$tmp/pwned" ] || fail 'question text was executed'
question=$(python3 "$here/dossier.py" item get "$item" | jq -r .item.question)
[ "$question" = 'Keep `legacy()` and "$(touch pwned)"?' ] || fail "question not literal: $question"
pass

# 18. A long paused question is truncated before the attach command, which always survives.
n=18
item=$(new_item longpause)
long=$(printf 'x%.0s' $(seq 1 300))
run worker-event --item "$item" --line "$(printf 'address-pr: needs input #15\nQuestion: %s' "$long")" --no-sync
expect '.push | endswith("; claude attach alpha-longpause")' true
expect '.push | length < 200' true
# With a recorded session, the attach command uses its short id, which never matches by prefix.
item=$(new_item sessionpause)
python3 - "$item" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read().replace("worker: alpha-sessionpause\n", "worker: alpha-sessionpause\nsessionId: 0123abcd-ffff-0000-0000-000000000000\n", 1)
open(path, "w").write(text)
PY
run worker-event --item "$item" --line "$(printf 'address-pr: needs input #16\nQuestion: Ship it?')" --no-sync
expect '.push | endswith("; claude attach 0123abcd")' true
pass

# All --no-sync cases so far leave boards absent.
[ ! -e "$tmp/vault/Features/alpha/board.md" ] || fail '--no-sync wrote feature board'
[ ! -e "$tmp/vault/Features/_project/board.md" ] || fail '--no-sync wrote project board'

# 19. Without --no-sync, worker-event pushes the item, log, and both boards.
n=19
git init -q --bare --initial-branch=main "$tmp/vault-remote.git"
git clone -q "$tmp/vault-remote.git" "$tmp/sync-vault" 2>/dev/null
git -C "$tmp/sync-vault" config user.name "Events Test"
git -C "$tmp/sync-vault" config user.email "events@example.invalid"
mkdir -p "$tmp/sync-vault/Features/alpha/items"
item="$tmp/sync-vault/Features/alpha/items/synced.md"
printf '%s\n' '---' 'slug: synced' 'title: synced' 'stage: implement' 'status: running' 'workerKind: plan' 'notified: []' '---' >"$item"
: >"$tmp/sync-vault/Features/alpha/log.md"
git -C "$tmp/sync-vault" add -A && git -C "$tmp/sync-vault" commit -qm seed && git -C "$tmp/sync-vault" push -q -u origin main 2>/dev/null
run worker-event --item "$item" --line 'feature-plan: done plans/synced.md'
expect .synced.ok true
git -C "$tmp/vault-remote.git" log -1 --format=%s main | grep -Fxq 'pm: plan-done (board)' || fail 'board commit not pushed'
git -C "$tmp/vault-remote.git" show main:Features/alpha/items/synced.md | grep -Fq 'status: idle' || fail 'item not pushed'
git -C "$tmp/vault-remote.git" show main:Features/alpha/log.md | grep -Fq 'plan-done' || fail 'log not pushed'
git -C "$tmp/vault-remote.git" show main:Features/alpha/board.md | grep 'synced' | grep -Fq 'idle' || fail 'feature board stale'
git -C "$tmp/vault-remote.git" show main:Features/_project/board.md | grep -Fq 'synced' || fail 'project board stale'
pass

# 20. Standalone events use the project label and their own log, without feature churn.
n=20
python3 "$here/dossier.py" init-project --vault "$tmp/vault" >/dev/null || fail 'init-project'
python3 "$here/dossier.py" item new --feature-dir "$tmp/vault/Features/_project" --slug fix-x --title 'Fix X' --set workerKind=plan >/dev/null || fail 'standalone item'
item="$tmp/vault/Features/_project/items/fix-x.md"
cp "$tmp/vault/Features/alpha/log.md" "$tmp/feature-log-before"
run worker-event --item "$item" --line 'feature-plan: done plans/fix-x.md' --no-sync
expect .event '"plan-done"'
expect '.push | startswith("[project]")' true
grep -Fq 'plan-done: plans/fix-x.md' "$tmp/vault/Features/_project/log.md" || fail 'standalone log missing event'
cmp -s "$tmp/feature-log-before" "$tmp/vault/Features/alpha/log.md" || fail 'standalone event changed feature log'
cp "$tmp/vault/Features/_project/log.md" "$tmp/project-log-before"
run worker-event --item "$item" --line 'feature-plan: done plans/fix-x.md' --no-sync
expect .push null
cmp -s "$tmp/project-log-before" "$tmp/vault/Features/_project/log.md" || fail 'duplicate standalone event appended log'
pass

# 21. A synced project item regenerates only the project board.
n=21
git init -q --bare --initial-branch=main "$tmp/project-remote.git"
git clone -q "$tmp/project-remote.git" "$tmp/project-vault" 2>/dev/null
git -C "$tmp/project-vault" config user.name 'Events Test'
git -C "$tmp/project-vault" config user.email events@example.invalid
python3 "$here/dossier.py" init-project --vault "$tmp/project-vault" >/dev/null || fail 'init-project'
# An unrelated feature exists, but its board must not be generated.
mkdir -p "$tmp/project-vault/Features/alpha/items"
python3 "$here/dossier.py" item new --feature-dir "$tmp/project-vault/Features/_project" --slug standalone --title Standalone --set status=running >/dev/null || fail 'project item'
item="$tmp/project-vault/Features/_project/items/standalone.md"
git -C "$tmp/project-vault" add -A && git -C "$tmp/project-vault" commit -qm seed && git -C "$tmp/project-vault" push -q -u origin main 2>/dev/null
run worker-event --item "$item" --line 'feature-plan: done plans/standalone.md'
expect .synced.ok true
git -C "$tmp/project-remote.git" show main:Features/_project/board.md | grep 'standalone' | grep -Fq 'idle' || fail 'standalone board stale'
[ ! -e "$tmp/project-vault/Features/alpha/board.md" ] || fail 'project sync wrote feature board'
pass

# 22. --no-sync on a tracked vault makes no commit and leaves boards untouched.
n=22
before=$(git -C "$tmp/project-vault" rev-parse HEAD)
cp "$tmp/project-vault/Features/_project/board.md" "$tmp/board-before"
run worker-event --item "$item" --line 'feature-plan: done plans/changed.md' --no-sync
expect .synced false
[ "$before" = "$(git -C "$tmp/project-vault" rev-parse HEAD)" ] || fail '--no-sync committed'
cmp -s "$tmp/board-before" "$tmp/project-vault/Features/_project/board.md" || fail '--no-sync changed board'
pass

# Wait fixtures are isolated from worker-event cases.
wait_vault="$tmp/wait-vault"
wait_feature="$wait_vault/Features/alpha"
mkdir -p "$wait_feature/items"
wait_item="$wait_feature/items/active.md"
export CLAUDE_AGENTS='[{"name":"alpha-active","sessionId":"live-session","status":"busy","state":"working"}]'
export CLAUDE_AGENTS_MARKER="$tmp/agents-polled"
wait_new() {
  rm -f "$wait_item"
  python3 "$here/dossier.py" item new --feature-dir "$wait_feature" --slug active --title Active --set status=running --set stage=implement --set worker=alpha-active --set sessionId=live-session >/dev/null || fail 'wait fixture'
}
start_wait() {
  rm -f "$CLAUDE_AGENTS_MARKER"
  python3 "$script" wait --vault "$wait_vault" --interval 0.1 --timeout "${1:-3}" >"$tmp/wait.out" 2>"$tmp/wait.err" &
  wait_pid=$!
}
polled() {
  local attempt
  for attempt in $(seq 1 200); do
    [ ! -e "$CLAUDE_AGENTS_MARKER" ] || return 0
    sleep 0.01
  done
  fail 'wait did not poll agents'
}
finish_wait() {
  wait "$wait_pid" || fail "wait exit $?"
  out=$(cat "$tmp/wait.out")
  [ "$(wc -l <"$tmp/wait.out")" -eq 1 ] || fail 'wait expected one JSON line'
  jq -e 'type == "object"' <<<"$out" >/dev/null || fail 'wait not JSON object'
}

# 23. No running item returns immediately, without polling Claude.
n=23
start_wait
finish_wait
expect .wait '"none"'; expect 'has("warnings")' false
[ ! -e "$CLAUDE_AGENTS_MARKER" ] || fail 'none polled agents'
pass

# 24. A running item becoming idle returns its old and new values.
n=24
wait_new
start_wait
polled
python3 "$here/dossier.py" item set "$wait_item" status=idle >/dev/null || fail 'set idle'
finish_wait
expect .wait '"changed"'
expect '.items | length' 1
expect '.items[0] | [.oldStatus,.newStatus,.oldStage,.newStage]' '["running","idle","implement","implement"]'
expect '.items[0].item' "$(jq -nc --arg path "$wait_item" '$path')"
expect 'has("warnings")' false
pass

# 25. A finished worker with no live status counts as gone after two polls.
n=25
wait_new
export CLAUDE_AGENTS='[{"name":"alpha-active","sessionId":"live-session","state":"done"}]'
start_wait
finish_wait
expect .wait '"worker-gone"'
expect '.items[0] | [.worker,.sessionId,.state]' '["alpha-active","live-session","done"]'
pass

# 26. A live busy worker times out; wait writes no vault files.
n=26
export CLAUDE_AGENTS='[{"name":"alpha-active","sessionId":"live-session","status":"busy","state":"working"}]'
before=$(find "$wait_vault" -type f -print0 | sort -z | xargs -0 sha256sum)
start_wait 0.4
finish_wait
expect .wait '"timeout"'; expect 'has("warnings")' false
after=$(find "$wait_vault" -type f -print0 | sort -z | xargs -0 sha256sum)
[ "$before" = "$after" ] || fail 'wait changed vault files'
pass

# 27. Claude failure never signals gone; later item change retains one warning.
n=27
export CLAUDE_AGENTS_RC=1
start_wait
polled
sleep 0.25
python3 "$here/dossier.py" item set "$wait_item" status=idle >/dev/null || fail 'set idle'
finish_wait
expect .wait '"changed"'; expect '.warnings | length' 1
expect '.warnings[0] | startswith("warning: claude agents failed:")' true
unset CLAUDE_AGENTS_RC
pass

# 28. An initially idle second item becoming running ends the wait.
n=28
wait_new
python3 "$here/dossier.py" item new --feature-dir "$wait_feature" --slug second --title Second --set status=idle >/dev/null || fail 'second item'
start_wait
polled
python3 "$here/dossier.py" item set "$wait_feature/items/second.md" status=running >/dev/null || fail 'launch second'
finish_wait
expect .wait '"changed"'
expect '.items[0] | [.oldStatus,.newStatus]' '["idle","running"]'
expect '.items[0].item | endswith("/second.md")' true
pass

# 29. Invalid polling values and a missing Features directory are usage errors.
n=29
for args in '--interval 0' '--interval -1' '--interval nan' '--timeout -1' '--timeout inf'; do
  # Deliberate splitting: each fixture contains one option and its value.
  out=$(python3 "$script" wait --vault "$wait_vault" $args 2>"$tmp/error")
  rc=$?
  [ "$rc" -eq 2 ] || fail "invalid $args exit $rc"
  [ -s "$tmp/error" ] || fail 'missing usage diagnostic'
done
out=$(python3 "$script" wait --vault "$tmp/missing" 2>"$tmp/error")
[ "$?" -eq 2 ] || fail 'missing Features exit'
grep -Fq 'Features directory not found' "$tmp/error" || fail 'missing Features diagnostic'
pass

# 30. A partial item write is retried, warns once, and is never a change itself.
n=30
wait_new
python3 "$here/dossier.py" item set "$wait_feature/items/second.md" status=idle >/dev/null || fail 'reset second'
start_wait
polled
cp "$wait_item" "$tmp/valid-item"
printf '%s\n' '---' 'status: running' >"$wait_item"
sleep 0.35
kill -0 "$wait_pid" 2>/dev/null || fail 'partial write ended wait'
cp "$tmp/valid-item" "$wait_item"
python3 "$here/dossier.py" item set "$wait_item" status=idle >/dev/null || fail 'recover item'
finish_wait
expect .wait '"changed"'; expect '.warnings | length' 1
expect '.warnings[0] | contains("cannot parse item")' true
pass

# 31. Poll semantics: deletion, new launch, stage/updated changes, worker identity,
# two consecutive gone polls, and failures between polls. Fake time avoids races.
n=31
python3 - "$here" "$tmp/poll-vault" <<'PY' || fail 'poll semantics'
import argparse
from pathlib import Path
import sys
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
import dossier
import events

vault = Path(sys.argv[2])
item = vault / 'Features/alpha/items/active.md'
item.parent.mkdir(parents=True)
base = dict(slug='active', status='running', stage='implement', updated='before',
            worker='alpha-active', sessionId='session')

def write(data):
    # Preserve explicit updated values for deterministic updated-only changes.
    item.write_text('---\n' + ''.join(f'{key}: {value}\n' for key, value in data.items()) + '---\n')

def scenario(records, mutate=None, timeout=0.6):
    write(base)
    second = item.with_name('new.md')
    second.unlink(missing_ok=True)
    clock = [0.0]
    polls = [0]
    def sleep(seconds):
        clock[0] += seconds
        polls[0] += 1
        if mutate:
            mutate(polls[0])
    with patch.object(events.time, 'monotonic', side_effect=lambda: clock[0]), \
         patch.object(events.time, 'sleep', side_effect=sleep), \
         patch.object(events, 'agent_records', side_effect=records) as agents:
        result = events.wait(argparse.Namespace(vault=str(vault), interval=0.1, timeout=timeout))
    return result, agents.call_count

result, calls = scenario([], lambda poll: item.unlink() if poll == 1 else None)
assert result['wait'] == 'changed' and calls == 0, result
assert result['items'][0]['newStatus'] is None and result['items'][0]['newStage'] is None
for key, value in [('stage', 'pr'), ('updated', 'after')]:
    result, calls = scenario([], lambda poll: write({**base, key: value}))
    assert result['wait'] == 'changed' and calls == 0, result
second = item.with_name('new.md')
result, _ = scenario([], lambda poll: second.write_text('---\nstatus: running\nstage: plan\n---\n'))
assert result['items'][0]['oldStatus'] is None and result['items'][0]['newStatus'] == 'running', result

live_session = {'name': 'renamed', 'sessionId': 'session', 'status': 'idle'}
finished_name = {'name': 'alpha-active', 'state': 'stopped'}
result, _ = scenario([([live_session, finished_name], None)] * 10)
assert result == {'wait': 'timeout'}, result
for status in ['busy', 'idle', 'waiting']:
    # A stale live name cannot mask an absent session.
    result, calls = scenario([([{'name': 'alpha-active', 'sessionId': 'other', 'status': status}], None)] * 10)
    assert result['wait'] == 'worker-gone' and calls == 2, (result, calls)
    # Session prefixes and short ids match live records regardless of worker name.
    for identity in [{'sessionId': 'session-full'}, {'id': 'session'}]:
        result, _ = scenario([([{'name': 'renamed', 'status': status, **identity}], None)] * 10)
        assert result == {'wait': 'timeout'}, result
    # Without a session, fall back to the newest record with the worker name.
    def no_session(_poll):
        write({key: value for key, value in base.items() if key != 'sessionId'})
    older = {'name': 'alpha-active', 'state': 'done', 'startedAt': 1}
    newer = {'name': 'alpha-active', 'status': status, 'startedAt': 2}
    for rows in [[older, newer], [newer, older]]:
        result, _ = scenario([(rows, None)] * 10, no_session)
        assert result == {'wait': 'timeout'}, result
    # The newest finished record also wins over an older live record.
    newer = {'name': 'alpha-active', 'state': 'stopped', 'startedAt': 3}
    older = {'name': 'alpha-active', 'status': status, 'startedAt': 2}
    result, calls = scenario([([older, newer], None)] * 10, no_session)
    assert result['wait'] == 'worker-gone' and calls == 2, (result, calls)
    assert result['items'][0]['state'] == 'stopped', result
result, calls = scenario([([], None), ([], 'warning: unavailable'), ([], None), ([], None)])
assert result['wait'] == 'worker-gone' and calls == 4, (result, calls)
assert result['warnings'] == ['warning: unavailable']
result, calls = scenario([([], None), ([live_session], None), ([], None), ([], None)])
assert result['wait'] == 'worker-gone' and calls == 4, (result, calls)
result, _ = scenario([([], 'warning: unavailable')] * 10)
assert result == {'wait': 'timeout', 'warnings': ['warning: unavailable']}, result
result, calls = scenario([], timeout=0)
assert result == {'wait': 'timeout'} and calls == 0, result

# Invalid JSON and failed commands produce warnings rather than gone evidence.
from subprocess import CompletedProcess
for output in ['broken', 'null', '{"agents":null}']:
    with patch.object(events.subprocess, 'run', return_value=CompletedProcess([], 0, output, '')):
        records, warning = events.agent_records()
        assert records == [] and warning == 'warning: claude agents returned invalid JSON'
with patch.object(events.subprocess, 'run', side_effect=FileNotFoundError('claude missing')):
    records, warning = events.agent_records()
    assert not records and 'claude agents failed:' in warning
PY
pass

# 32. Session lookup ignores stale same-name records; legacy output stays identical.
n=32
export CLAUDE_AGENTS='[{"name":"alpha","sessionId":"current-full","id":"short","status":"busy","state":"working","startedAt":2},{"name":"alpha","sessionId":"old","status":"waiting","state":"done","waitingFor":"user","startedAt":1}]'
run agents
legacy=$out
expect . '{"byName":{"alpha":{"status":"waiting","state":"done","waitingFor":"user"}}}'
run agents --session current --worker alpha
expect '.worker | [.sessionId,.status,.startedAt]' '["current-full","busy",2]'
expect 'del(.worker)' "$legacy"
run agents --session short
expect .worker.sessionId '"current-full"'
run agents --session missing --worker alpha
expect .worker null
run agents --worker alpha
expect .worker.sessionId '"current-full"'
export CLAUDE_AGENTS='[{"name":"alpha","sessionId":"current-full","state":"stopped","startedAt":3},{"name":"alpha","sessionId":"old","status":"idle","startedAt":1}]'
run agents --session current
expect '.worker | [.sessionId,.state,has("status")]' '["current-full","stopped",false]'
run agents --worker alpha
expect .worker.sessionId '"current-full"'
pass

# 33. last-reply finds transcripts for paths containing underscores and spaces.
n=33
mkdir -p "$tmp/repo_under score"
slug=$(realpath "$tmp/repo_under score" | LC_ALL=C sed 's#[^A-Za-z0-9]#-#g')
mkdir -p "$HOME/.claude/projects/$slug"
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"feature-plan: done plans/underscore.md"}]}}' >"$HOME/.claude/projects/$slug/underscore.jsonl"
run last-reply --session underscore --cwd "$tmp/repo_under score"
expect .line '"feature-plan: done plans/underscore.md"'
pass

# 34. Without --no-sync, worker-event succeeds on a vault without git.
n=34
export GIT_CEILING_DIRECTORIES="$tmp"
plain="$tmp/plain-vault"
item="$plain/Features/alpha/items/local.md"
mkdir -p "$plain/Features/alpha/items"
printf '%s\n' --- 'slug: local' 'title: local' 'stage: implement' 'status: running' 'notified: []' --- >"$item"
run worker-event --item "$item" --line 'feature-plan: done plans/local.md'
expect .synced.ok true
expect .synced.mode '"local"'
grep -Fq 'stage: plan' "$item" || fail 'item not updated'
grep -Fq 'plan-done: plans/local.md' "$plain/Features/alpha/log.md" || fail 'log not updated'
grep -Eq '^\| \[\[items/local\]\] \| idle \|' "$plain/Features/alpha/board.md" || fail 'feature board not updated'
grep -Fq '[[Features/alpha/items/local\|local]] | idle |' "$plain/Features/_project/board.md" || fail 'project board not updated'
[ ! -e "$plain/.git" ] || fail 'sync created .git'
pass
