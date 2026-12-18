#!/bin/bash
# Checks the loop's refusal hooks: bash loop-issues/hooks/test.sh
set -u
hooks=$(cd "$(dirname "$0")" && pwd)
bypass="$hooks/refuse-hook-bypass.sh"
running="$hooks/loop-running.sh"
issue="$hooks/../../issue/hooks/guard-issue-create.sh"
tmp=$(mktemp -d)/loop-9 && mkdir "$tmp"
trap 'rm -rf "${tmp%/*}"' EXIT
export HOME="$tmp"
git init -q "$tmp/guarded" && git -C "$tmp/guarded" remote add origin git@forge:g/p.git

# expect <deny|pass> <script> <input json> [hook arguments…]
expect() {
  local want=$1 script=$2 input=$3 got
  shift 3
  "$script" "$@" <<<"$input" 2>"$tmp/reason"
  case $? in 0) got=pass ;; 2) got=deny ;; *) got=error ;; esac
  [ "$got" = "$want" ] || { echo "FAIL $group: want $want, got $got: $input" >&2; exit 1; }
}
command_input() { jq -nc --arg c "$1" --arg cwd "${2:-$tmp}" '{tool_input: {command: $c}, cwd: $cwd}'; }

group=bypass_refused
for c in 'git commit --no-verify -m x' 'git commit -n' 'cd x && git -C y commit -nm x' \
  'git commit -an -m x' 'git commit -m "it'\''s" -n' \
  'git config core.hooksPath /dev/null' 'git -c core.hooksPath=/dev/null commit -m x' \
  "$(printf 'git commit \\\n  --no-verify -m x')" \
  "$(printf 'cat > f <<EOF\nx\nEOF\njq . <<<y\ngit commit --no-verify -F f')" \
  "$(printf 'echo "1<<2"\ngit commit --no-verify -m x')"; do
  expect deny "$bypass" "$(command_input "$c")"
done

group=hookless_repo_or_inert_flag_passes
git init -q "$tmp/bare-hooks"
for c in 'git commit --no-verify -m x' 'git commit -n -m x'; do expect pass "$bypass" "$(command_input "$c" "$tmp/bare-hooks")"; done
expect deny "$bypass" "$(command_input 'git config core.hooksPath /dev/null' "$tmp/bare-hooks")"
printf '#!/bin/sh\n' >"$tmp/guarded/.git/hooks/pre-commit" && chmod +x "$tmp/guarded/.git/hooks/pre-commit"
for c in 'git commit --no-verify=false -m x' 'git commit --dry-run --no-verify -m x'; do expect pass "$bypass" "$(command_input "$c" "$tmp/guarded")"; done
for c in 'git commit --no-verify -m x' 'git commit --no-verify=true -m x' 'git commit --dry-run -m x && git commit -n -m y'; do
  expect deny "$bypass" "$(command_input "$c" "$tmp/guarded")"
done
rm "$tmp/guarded/.git/hooks/pre-commit"

group=plain_git_passes
for c in 'git commit -m x' 'git commit -am "doc: forbid --no-verify"' \
  'git config --get core.hooksPath' 'git log -n 3' 'git log --grep=commit -n 3' \
  'git status -uno' 'git log -n 5' 'git diff --name-only' 'git commit -uno -m x' \
  'git commit -amn' 'git commit -m "it'\''s x" && git log --format='\''%h'\'' -n 5' \
  "$(printf 'git commit -F- <<'\''EOF'\''\nRefuses git commit --no-verify.\nEOF')"; do
  expect pass "$bypass" "$(command_input "$c")"
done

group=question_refused_while_running
CLAUDE_CODE_SESSION_ID=s1 "$running" start
expect deny "$running" '{"session_id":"s1"}'
grep -q BLOCKED "$tmp/reason" || { echo "FAIL $group: reason does not name BLOCKED" >&2; exit 1; }

group=question_allowed_after_stop_or_elsewhere
expect pass "$running" '{"session_id":"s2"}'
CLAUDE_CODE_SESSION_ID=s1 "$running" stop
expect pass "$running" '{"session_id":"s1"}'

group=issue_create_refused_on_listed
expect deny "$issue" "$(command_input 'glab api projects/g%2Fp/issues -f title=x')" g/p
expect deny "$issue" "$(command_input 'gh issue create -R g/p -t x')" g/p
expect deny "$issue" "$(command_input 'gh issue create -t x' "$tmp/guarded")" g/p
expect deny "$issue" '{"tool_name":"mcp__gitlab__create_issue","tool_input":{"project_id":"g%2Fp"}}' g/p

group=publisher_and_unlisted_pass
expect pass "$issue" "$(command_input 'gh issue create -t x' "$tmp/guarded" | jq -c '.agent_type = "issue-publisher"')" g/p
expect pass "$issue" "$(command_input 'gh issue create -R o/q -t x')" g/p
expect pass "$issue" "$(command_input 'glab api projects/g%2Fp/issues/12/notes -f body=x')" g/p
expect pass "$issue" "$(command_input 'gh issue create -R g/p -t x')"
expect pass "$issue" "$(command_input "rg -n 'gh issue create' docs" "$tmp/guarded")" g/p

gate="$hooks/merge-gate.sh"
git init -q "$tmp/repo" && cd "$tmp/repo" && git remote add origin git@forge:t/repo.git || exit 1
mkdir -p web api "$tmp/report/qa" && touch web/a api/a
commit() { [ $# -eq 0 ] || git add "$@"; git -c user.name=t -c user.email=t@t commit -qm x --allow-empty; }
commit && commit api/a && commit web/a
verdict() { printf '## Verdict\n\n**%s** — x\n%s\nhead: %s\n' "$2" "${3:-}" "$(git rev-parse HEAD)" >"$tmp/report/qa/verdict-$1.md"; }

group=back_lot_passes_without_verdict
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD~1 web

group=front_lot_refused_without_go
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD web
grep -q 'missing QA GO: .*/qa/verdict-1.md' "$tmp/reason" || { echo "FAIL $group: reason does not name the verdict" >&2; exit 1; }
verdict 1 NO-GO
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD web
grep -q 'verdict-1.md (NO-GO)' "$tmp/reason" || { echo "FAIL $group: reason does not name the NO-GO" >&2; exit 1; }
verdict 2 GO-PROVISIONAL '| 3 | UI | / | x | BLOCKED(budget) | - |'
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD web

group=front_lot_passes_on_go
verdict 3 GO
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD web

group=front_change_after_verdict_head_refused
verdict 3 GO
commit web/a && echo x >web/a && commit web/a
expect deny "$gate" '' "$tmp/report" HEAD~4 HEAD web
grep -q "changed after the QA verdict's head" "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
verdict 3 GO
expect pass "$gate" '' "$tmp/report" HEAD~4 HEAD web

group=closing_fix_merged_outside_its_dir_refused
git -c user.name=t -c user.email=t@t commit -qm 'Merge closing-fix-7 into loop/x' --allow-empty
expect deny "$gate" '' "$tmp/report" HEAD~1 HEAD
grep -q 'closing fix-7 merged outside' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
git reset -q --hard HEAD~1

group=verdict_word_read_in_qa_skill_format
verdict 4 GO-PROVISIONAL.
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD web
verdict 4 GO-PROVISIONAL 'Tally: 9 BLOCKED(env), 0 BLOCKED(budget).'
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD web
printf '# QA run 5 — GO\nhead: %s\n' "$(git rev-parse HEAD)" >"$tmp/report/qa/verdict-5.md"
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD web
printf '# QA run 6\n\n**ABORTED.** x\n' >"$tmp/report/qa/verdict-6.md"
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD web

group=latest_round_wins_numerically
verdict 9 GO
verdict 10 NO-GO
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD web
grep -q 'verdict-10.md (NO-GO)' "$tmp/reason" || { echo "FAIL $group: verdict-9 beat verdict-10" >&2; exit 1; }

group=closing_gate_audit_review_captures
verdict 11 GO
merge() { git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "Merge branch 'agent/$1' into 'loop'"; }
printf '%s\n' '- [ ] x' >"$tmp/constats.md"
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD~1
grep -q 'audit due' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '- [x] x' >"$tmp/constats.md"
mkdir -p "$tmp/issue-5" "$tmp/issue-7" && touch "$tmp/issue-5/deliver.md" "$tmp/issue-7/deliver.md" && merge issue-5
expect deny "$gate" '' "$tmp/report" HEAD~1 HEAD
grep -q 'issue-5 merged without review' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
echo 'MERGEABLE x' >"$tmp/issue-5/review-1.md.done" && echo 'REWORK x' >"$tmp/issue-5/review-2.md.done"
expect deny "$gate" '' "$tmp/report" HEAD~1 HEAD
printf 'Verdict : MERGEABLE — x\n' >"$tmp/issue-5/review-3.md" && echo 'review 3 written' >"$tmp/issue-5/review-3.md.done"
touch "$tmp/issue-5/review-1.md" "$tmp/issue-5/review-2.md" "$tmp/issue-5/review-response-3.md"
expect pass "$gate" '' "$tmp/report" HEAD~1 HEAD
printf '## Verdict\nMERGEABLE x\n' >"$tmp/issue-5/review-3.md" && : >"$tmp/issue-5/review-3.md.done"
mkdir -p "$tmp/issue-12-t2" && touch "$tmp/issue-12-t2/deliver.md" && merge issue-12-t2
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD
grep -q 'issue-12-t2 merged without review' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
rm -r "$tmp/issue-12-t2" && merge issue-5
echo '<!-- capture: home -->' >"$tmp/issue-5/mr-description.md"
printf '%s\n' '- **#5** !1 x' '- **#50** !2 ![a](/uploads/a.png)' >"$tmp/report/mr-body.md"
expect deny "$gate" '' "$tmp/report" HEAD~1 HEAD
grep -q '#5 without a capture' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '- **#5** !1 x' '  ![a](/uploads/a.png)' >"$tmp/report/mr-body.md"
expect pass "$gate" '' "$tmp/report" HEAD~1 HEAD
rm -r "$tmp/issue-5" "$tmp/issue-7" "$tmp/constats.md" "$tmp/report/mr-body.md"

group=merge_gate_dry_run_lists_every_refusal
printf '%s\n' '- [ ] x' >"$tmp/constats.md" && mkdir -p "$tmp/issue-5"
expect deny "$gate" '' --dry-run "$tmp/report" HEAD~1 HEAD
grep -q 'audit due' "$tmp/reason" && grep -q 'issue-5 merged without review' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
expect deny "$gate" '' "$tmp/report" HEAD~1 HEAD
[ "$(grep -c BLOCKED "$tmp/reason")" = 1 ] || { echo "FAIL $group: not first-refusal only: $(cat "$tmp/reason")" >&2; exit 1; }
rm -r "$tmp/issue-5" "$tmp/constats.md"

group=in_lot_rows_of_every_verdict_and_mockup_pass
verdict 12 NO-GO '| b1 | UI | in-lot | x |'
verdict 13 GO
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD~1
grep -q 'in-lot verdict-12:b1 unpaid' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
mkdir -p "$tmp/report/fix-1" "$tmp/issue-6/mockups" && echo 'verdict-12:b1' >"$tmp/report/fix-1/issue.md"
echo "MERGEABLE x" | tee "$tmp/report/fix-1/review-1.md" >"$tmp/report/fix-1/review-1.md.done" && merge closing-fix-1-r9
expect pass "$gate" '' "$tmp/report" HEAD~1 HEAD
merge closing-fix-2-r1215 && merge closing-fix-3 && expect pass "$gate" '' "$tmp/report" HEAD~3 HEAD && git reset -q --hard HEAD~2
rm "$tmp/report/qa/verdict-13.md"
expect pass "$gate" '' "$tmp/report" HEAD~5 HEAD web
touch "$tmp/issue-6/mockups/a.png" && echo "MERGEABLE x" | tee "$tmp/issue-6/review-1.md" >"$tmp/issue-6/review-1.md.done" && merge issue-6
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD
grep -q 'issue-6 without its mockup pass' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '| m<k> | <screen> | in-lot | <difference> | <mockup> | <capture> |' '| m1 | home | in-lot | x | a.png | b.png |' >"$tmp/report/qa/mockup-issue-6.md"
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD
grep -q 'in-lot mockup-issue-6:m1 unpaid' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
echo 'mockup-issue-6:m1' >"$tmp/report/qa/waived.md"
expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD
echo 'mockup-issue-6:m1 → #42' >"$tmp/report/qa/waived.md"
expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD
rm "$tmp/report/qa/waived.md"

# Forge doubles: issue <n> is $tmp/forge/<n>.body with state $tmp/forge/<n>.state (opened|closed).
check="$hooks/check.sh"
mkdir -p "$tmp/bin" "$tmp/forge"
# Labels: one per line of $tmp/forge/<n>.labels.
printf '%s\n' '#!/bin/bash' 'f='"$tmp"'/forge/${3##*/}' 'l=$(jq -Rn "[inputs]" 2>/dev/null <$f.labels || echo [])' \
  'jq -n --rawfile b $f.body --arg s "$(cat $f.state)" --argjson l "$l" '\''{body: $b, state: (if $s == "opened" then "OPEN" else "CLOSED" end), labels: [$l[] | {name: .}]}'\''' >"$tmp/bin/gh"
printf '%s\n' '#!/bin/bash' 'f='"$tmp"'/forge/${2##*/}' 'l=$(jq -Rn "[inputs]" 2>/dev/null <$f.labels || echo [])' \
  'jq -n --rawfile b $f.body --arg s "$(cat $f.state)" --argjson l "$l" '\''{description: $b, state: $s, labels: $l}'\''' >"$tmp/bin/glab"
chmod +x "$tmp/bin/gh" "$tmp/bin/glab"
export PATH="$tmp/bin:$PATH"
sections=(Category Summary 'Current behavior' 'Desired behavior' 'Acceptance criteria')
# forge_issue <n> <state> [body line…]: a body with every English template section.
forge_issue() {
  local n=$1
  echo "$2" >"$tmp/forge/$n.state"
  shift 2
  printf '%s\n' "$@" '**Category:** bug' '**Summary:** x' '**Current behavior:**' x \
    '**Desired behavior:**' x '**Acceptance criteria:**' '- [ ] x' >"$tmp/forge/$n.body"
}

group=merge_gate_deferred_row_on_forge
forge_issue 42 opened && echo needs-triage >"$tmp/forge/42.labels"
forge_issue 43 closed && echo needs-triage >"$tmp/forge/43.labels"
forge_issue 44 opened
for url in https://github.com/o/r/issues/42 https://gitlab.com/g/p/-/issues/42; do
  echo "mockup-issue-6:m1 → #42 $url" >"$tmp/report/qa/deferred.md"
  expect pass "$gate" '' "$tmp/report" HEAD~2 HEAD
done
for line in 'mockup-issue-6:m1 → #43 https://gitlab.com/g/p/-/issues/43' 'mockup-issue-6:m1 → #44 https://github.com/o/r/issues/44' \
  'mockup-issue-6:m1 → #45 https://gitlab.com/g/p/-/issues/45' 'mockup-issue-6:m1 → #42 https://gitlab.com/g/p/-/issues/44' \
  'mockup-issue-6:m1 → #42'; do
  echo "$line" >"$tmp/report/qa/deferred.md"
  expect deny "$gate" '' "$tmp/report" HEAD~2 HEAD
done
rm -r "$tmp/issue-6" "$tmp/report/fix-1" "$tmp/report/qa/mockup-issue-6.md" "$tmp/report/qa/deferred.md"

group=issue_blocked_skipped
forge_issue 1 opened '> **Blocked by #7** — needs the table'
forge_issue 7 opened
for forge in gh glab; do
  expect deny "$check" '' issue "$forge" g/p 1 "${sections[@]}"
  [ "$(cat "$tmp/reason")" = 'blocked by #7' ] || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
done

forge_issue 5 opened 'Bloquée par #7'
expect deny "$check" '' issue gh g/p 5 "${sections[@]}"
[ "$(cat "$tmp/reason")" = 'blocked by #7' ] || { echo "FAIL $group (fr): $(cat "$tmp/reason")" >&2; exit 1; }

group=issue_closed_blocker_passes
forge_issue 7 opened 'Blocked by #70'
forge_issue 70 closed
expect pass "$check" '' issue gh g/p 7 "${sections[@]}"
[ ! -s "$tmp/reason" ] || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }

group=issue_forge_error
forge_issue 4 opened 'Blocked by #98'
for forge in gh glab; do
  expect error "$check" '' issue "$forge" g/p 99 "${sections[@]}"
  expect error "$check" '' issue "$forge" g/p 4 "${sections[@]}"
done

group=issue_outside_template
echo opened >"$tmp/forge/2.state"
printf '%s\n' '**Category:** bug' '**Summary:** x' '**Current behavior:**' x '**Desired behavior:**' x >"$tmp/forge/2.body"
expect deny "$check" '' issue gh g/p 2 "${sections[@]}"
[ "$(cat "$tmp/reason")" = 'outside template' ] || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }

group=issue_translated_template_passes
echo opened >"$tmp/forge/3.state"
printf '%s\n' '**Catégorie :** bug' '**Résumé :** x' '**Comportement actuel :**' x \
  '**Comportement attendu :**' x '**Critères d'\''acceptation :**' '- [ ] x' >"$tmp/forge/3.body"
expect pass "$check" '' issue gh g/p 3 'Catégorie' 'Résumé' 'Comportement actuel' 'Comportement attendu' "Critères d'acceptation"

group=contract_uncovered_besoin
printf '%s\n' '## Besoin' '- B1 — x' '- B10 — y' '' '## Tests' '- B10 — t' 'B1 has no test, prose only.' '' '## Formes' '- Fichiers : `a/x.md`' >"$tmp/c.md"
expect deny "$check" '' contract "$tmp/c.md"
grep -q 'B1 ' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }

group=contract_front_lists_every_besoin_without_e2e
printf '%s\n' '## Besoin' '- B1 — x' '- B2 — y' '- B3 — z' '' '## Tests' '- B1 — e2e/a.spec.ts' '- B2 — t' '- B3 — t' '' '## Formes' '- Fichiers : `apps/web/x.ts`' >"$tmp/c.md"
LOOP_FRONTEND='^apps/web/' expect deny "$check" '' contract "$tmp/c.md"
[ "$(cat "$tmp/reason")" = 'Besoins with no e2e/ test: B2 B3' ] || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }

group=contract_missing_readers
printf '%s\n' '## Besoin' '- B1 — x' '' '## Tests' '- B1 — t' '' '## Formes' '- Fichiers : `foo`' '- modifié `foo` — x' >"$tmp/c.md"
expect deny "$check" '' contract "$tmp/c.md"
grep -q 'foo' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
for readers in 'lu par : ' "lu par :$(printf '\t')" 'lu par personne, cf. a:b' 'lu par : aucun' 'lu par : aucune.' 'lu par : none — x'; do
  printf '%s\n' '## Besoin' '- B1 — x' '' '## Tests' '- B1 — t' '' '## Formes' '- Fichiers : `foo`' "- modifié \`foo\` — $readers" >"$tmp/c.md"
  expect deny "$check" '' contract "$tmp/c.md"
  grep -q 'foo' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
done

group=contract_complete_passes
printf '%s\n' '## Besoin' '- B1 — x' '' '## Tests' '- B1 — t' '' '## Formes' '- Fichiers : `foo`' '- modifié `foo` — lu par : bar' "- modifié \`baz\` — lu par$(printf '\302\240'): qux" '- modifié `quux` — lu par : Personne::new' '' '## Impact e2e' '- aucune — x' >"$tmp/c.md"
expect pass "$check" '' contract "$tmp/c.md"

group=contract_impact_e2e
mkdir -p "$tmp/guarded/e2e" && touch "$tmp/guarded/e2e/a.spec.ts" && git -C "$tmp/guarded" add e2e && git -C "$tmp/guarded" -c user.name=t -c user.email=t commit -qm t
c() { printf '%s\n' '## Besoin' '- B1 — x' '' '## Tests' '- B1 — t' '' '## Formes' '- Fichiers : `foo`' '' '## Tests modifiés' "$1" '' '## Impact e2e' "$2" >"$tmp/c.md"; }
for impact in '' '- e2e/b.spec.ts — intacte — x' '- e2e/a.spec.ts — modifiée'; do
  c '- `e2e/a.spec.ts` — x' "$impact"; (cd "$tmp/guarded" && expect deny "$check" '' contract "$tmp/c.md") || exit 1
done
c 'aucun' '- `e2e/a.spec.ts` — modifiée — x'; (cd "$tmp/guarded" && expect deny "$check" '' contract "$tmp/c.md") || exit 1
c '- `e2e/a.spec.ts` — x' '- `e2e/a.spec.ts` — modifiée — x'; (cd "$tmp/guarded" && expect pass "$check" '' contract "$tmp/c.md") || exit 1

group=tests_guard
r=$tmp/tg && git init -q "$r" && mkdir -p "$r/tests" && cd "$r" || exit 1
printf 'assert x\n' >tests/a_it.rs && printf 'fn f() {}\n#[cfg(test)]\nmod t {}\n' >b.rs && commit tests/a_it.rs b.rs
git branch -q base
printf 'keep\n' >tests/a_it.rs && commit tests/a_it.rs
printf '%s\n' '## Tests modifiés' '- `tests/a_it.rs` — x' >"$tmp/c.md"
expect deny "$check" '' tests "$tmp/c.md" base
grep -q 'drops an assertion' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '## Tests modifiés' '- `tests/a_it.rs::t` — x' >"$tmp/c.md"
expect pass "$check" '' tests "$tmp/c.md" base
printf 'fn f() {}\n#[cfg(test)]\nmod t { #[ignore] }\n' >b.rs && commit b.rs
expect deny "$check" '' tests "$tmp/c.md" base
grep -q 'outside Tests modifiés: b.rs' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '- `b.rs` — x' >>"$tmp/c.md"
expect deny "$check" '' tests "$tmp/c.md" base
grep -q 'adds a skip' "$tmp/reason" || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }
git rm -q b.rs && commit
printf '%s\n' '## Tests modifiés' '- `tests/a_it.rs::t` — x' >"$tmp/c.md"
expect deny "$check" '' tests "$tmp/c.md" base
grep -q 'outside Tests modifiés: b.rs' "$tmp/reason" || { echo "FAIL $group: deleted test module: $(cat "$tmp/reason")" >&2; exit 1; }
printf '%s\n' '- `b.rs` — x' >>"$tmp/c.md"
expect pass "$check" '' tests "$tmp/c.md" base
mkdir -p ci/lib && printf '#!/bin/bash\n' >ci/lib/frontend-lanes && printf '#!/bin/bash\necho "a.ts:1:1 no-x"; exit 1\n' >ci/lib/comply-added && chmod +x ci/lib/*
commit ci/lib/frontend-lanes ci/lib/comply-added
expect deny "$check" '' tests "$tmp/c.md" base
grep -qF 'red at `ci/lib/comply-added base HEAD`: a.ts:1:1 no-x' "$tmp/reason" || { echo "FAIL $group: comply-added red passed: $(cat "$tmp/reason")" >&2; exit 1; }
printf '#!/bin/bash\n' >ci/lib/comply-added && commit ci/lib/comply-added
expect pass "$check" '' tests "$tmp/c.md" base
touch dirty && expect deny "$check" '' tests "$tmp/c.md" base && grep -q 'uncommitted' "$tmp/reason" || { echo "FAIL $group: dirty tree passed" >&2; exit 1; }; rm dirty
git rm -rq ci && commit
cd "$tmp/repo" || exit 1

group=overlap_shared_file_holds
printf '%s\n' '## Formes' '- Fichiers : `a/x.md`, `a/y.md`' >"$tmp/new.md"
printf '%s\n' '## Formes' '- Fichiers : `a/x.md`, `a/z.md`' >"$tmp/other.md"
expect deny "$check" '' overlap "$tmp/new.md" "$tmp/other.md"
[ "$(cat "$tmp/reason")" = "$tmp/other.md: a/x.md" ] || { echo "FAIL $group: $(cat "$tmp/reason")" >&2; exit 1; }

group=overlap_disjoint_passes
printf '%s\n' '## Formes' '- Fichiers : `b/x.md`, `b/z.md`' >"$tmp/other.md"
expect pass "$check" '' overlap "$tmp/new.md" "$tmp/other.md"

group=overlap_generated_file_passes
printf '%s\n' '## Formes' '- Fichiers : `a/x.md`, `a/openapi.json`' >"$tmp/new.md"
printf '%s\n' '## Formes' '- Fichiers : `a/z.md`, `a/openapi.json`' >"$tmp/other.md"
LOOP_GENERATED='openapi\.json$' expect pass "$check" '' overlap "$tmp/new.md" "$tmp/other.md"

# df double: 50 GB free if $tmp/roomy-if holds, else 1.
slot="$hooks/slot.sh"
printf '%s\n' '#!/bin/bash' 'echo "Filesystem 1024-blocks Used Available Capacity Mounted"' \
  'bash -c "$(cat '"$tmp"'/roomy-if)" && gb=50 || gb=1' 'echo "disk 0 0 $((gb * 1048576)) 0% /"' >"$tmp/bin/df"
chmod +x "$tmp/bin/df"
fail() { echo "FAIL $group: $1" >&2; exit 1; }
g() { git -C "$tmp/repo" -c user.name=t -c user.email=t@t "$@"; }
git init -q "$tmp/repo" && echo a >"$tmp/repo/f" && g add f && g commit -qm a
mkdir -p "$tmp/wts"
for n in 1 2 3 4-t2; do
  g worktree add -q "$tmp/wts/issue-$n" -b "agent/issue-$n"
  touch -t 202001010000 "$tmp/repo/.git/worktrees/issue-$n/index"
done
echo b >"$tmp/wts/issue-3/f"

group=disk_below_threshold_held
echo false >"$tmp/roomy-if"
expect deny "$slot" '' disk 20 "$tmp/empty-wts" -
grep -q '^disk: 1 GB free < 20 GB$' "$tmp/reason" || fail "$(cat "$tmp/reason")"

group=disk_sweeps_clones_first
echo "[ -e $tmp/swept ]" >"$tmp/roomy-if"
expect pass "$slot" '' disk 20 "$tmp/wts" "echo x >>$tmp/sweeps; touch $tmp/swept" 2
[ "$(wc -l <"$tmp/sweeps")" -eq 1 ] && [ -d "$tmp/wts/issue-1" ] || fail "sweep not first"

group=disk_reclaims_then_passes
echo "[ ! -d $tmp/wts/issue-1 ]" >"$tmp/roomy-if"
touch "$tmp/wts/issue-1.env" "$tmp/wts/issue-4.env"
expect pass "$slot" '' disk 20 "$tmp/wts" true 2
[ ! -d "$tmp/wts/issue-1" ] && [ ! -e "$tmp/wts/issue-1.env" ] || fail "issue-1 or its env kept"
[ ! -d "$tmp/wts/issue-4-t2" ] && [ -e "$tmp/wts/issue-4.env" ] || fail "split task kept, or its issue env lost"
g rev-parse -q --verify agent/issue-1 >/dev/null || fail "branch of issue-1 lost"
[ -d "$tmp/wts/issue-2" ] && [ "$(cat "$tmp/wts/issue-3/f")" = b ] || fail "in-flight or dirty worktree touched"

group=env_hook_injects_slot_env
mkdir -p "$tmp/x-worktrees/issue-1-t2/sub" && echo FOO=bar >"$tmp/x-worktrees/issue-1.env"
# run_hook <mode> <command> [cwd]: any permission decision, then the command output.
run_hook() {
  local out
  out=$(command_input "$2" "${3:-$tmp}" | jq -c --arg m "$1" '.permission_mode = $m' | "$slot" env)
  [ -n "$out" ] || return 0
  jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$out"
  bash -c "$(jq -r .hookSpecificOutput.updatedInput.command <<<"$out")"
}
mkdir -p "$tmp/x-worktrees/issue-1"
for mode in auto default bypassPermissions; do
  [ "$(run_hook "$mode" "cd $tmp/x-worktrees/issue-1 && echo \"\$FOO\"")" = bar ] || fail "path or decision under $mode"
done
[ "$(run_hook auto 'echo "$FOO"' "$tmp/x-worktrees/issue-1-t2/sub")" = bar ] || fail "cwd of a split lot"
[ "$(HOME=$tmp run_hook auto 'cd $HOME/x-worktrees/issue-1 && echo "$FOO"')" = bar ] || fail "\$HOME path"
[ -z "$(run_hook auto "ls $tmp/x-worktrees/issue-10/x")" ] || fail "issue-10 took issue-1's env"
mkdir -p "$tmp/x-worktrees/slot-2" && echo FOO=baz >"$tmp/x-worktrees/slot-2.env"
[ "$(run_hook auto 'echo "$FOO"' "$tmp/x-worktrees/slot-2")" = baz ] || fail "slot worktree"
mkdir -p "$tmp/x-worktrees/loop-2026-10-15-lane" && echo FOO=lp >"$tmp/x-worktrees/loop-2026-10-15-lane.env"
[ "$(run_hook auto 'echo "$FOO"' "$tmp/x-worktrees/loop-2026-10-15-lane")" = lp ] || fail "lane worktree"

group=gate_recreates_once
expect pass "$slot" '' gate 'schema mismatch' "echo r >>$tmp/recreates; touch $tmp/migrated" \
  "[ -e $tmp/migrated ] || { echo schema mismatch; exit 1; }" >/dev/null
[ "$(wc -l <"$tmp/recreates")" -eq 1 ] || fail "recreated more than once"
expect deny "$slot" '' gate 'schema mismatch' "echo r >>$tmp/recreates2" 'echo schema mismatch; exit 1' >/dev/null
grep -q '^BLOCKED' "$tmp/reason" && [ "$(wc -l <"$tmp/recreates2")" -eq 1 ] || fail "second mismatch not BLOCKED"
"$slot" gate 'schema mismatch' "touch $tmp/recreates3" 'exit 3' >/dev/null
[ $? -eq 3 ] && [ ! -e "$tmp/recreates3" ] || fail "red without signal recreated or masked"
"$slot" gate 'schema mismatch' true 'exit 2' >/dev/null
[ $? -eq 1 ] || fail "a gate's own exit 2 read as a refusal"

# qa-up refuses a port held on any address, [::1] included.
port() {
  python3 -c '
import socket, sys
held = []
for _ in range(100):
    v4 = socket.socket(); v4.bind(("0.0.0.0", 0)); p = v4.getsockname()[1]
    try:
        v6 = socket.socket(socket.AF_INET6); v6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        v6.bind(("::", p))
    except OSError: continue
    held += [v4, v6]
    if len(held) == 2 * int(sys.argv[1]): print(*(s.getsockname()[1] for s in held[::2])); break
else: sys.exit("no free port")' "${1:-1}"
}
serve() { echo "python3 -m http.server $1 --bind 127.0.0.1"; }
up() { curl -sf -o /dev/null --retry 30 --retry-delay 1 --retry-connrefused --max-time 2 "http://127.0.0.1:$1/"; }
cleanup() {
  for s in "$tmp"/qa*.md; do "$slot" qa-down "$s"; done
  rm -rf "$tmp"
}
trap cleanup EXIT

group=qa_probe_then_down_frees_slot
a=$(port)
timeout 10 "$slot" qa-up "$tmp/qa1.md" "$tmp/qa1.log" "$(serve "$a")" "$a" || fail "qa-up did not return"
up "$a" && grep -q 'GET /' "$tmp/qa1.log" || fail "stack down or log empty"
expect deny "$slot" '' qa-probe idp=true cors=false port=false
grep -q cors "$tmp/reason" && ! grep -q port "$tmp/reason" || fail "$(cat "$tmp/reason")"
pgid=$(awk '$1 == "pgid:" { print $2 }' "$tmp/qa1.md")
expect pass "$slot" '' qa-down "$tmp/qa1.md"
! (exec 3<>"/dev/tcp/127.0.0.1/$a") 2>/dev/null && ! kill -0 -- "-$pgid" 2>/dev/null || fail "slot still held"
expect pass "$slot" '' qa-down "$tmp/qa1.md"
expect pass "$slot" '' qa-down "$tmp/absent.md"

group=env_check_names_every_unset
printf 'echo ${D_REQ:?w}\n' >"$tmp/inner.sh"
printf '. "%s"\necho ${A_REQ:?x} ${B_REQ?y} ${C_OPT:-z}\n' "$tmp/inner.sh" >"$tmp/outer.sh"
A_REQ=1 expect deny "$slot" '' env-check "$tmp/outer.sh"
[ "$(cat "$tmp/reason")" = 'env-check: unset B_REQ D_REQ' ] || fail "$(cat "$tmp/reason")"
A_REQ=1 B_REQ=1 D_REQ=1 expect pass "$slot" '' env-check "$tmp/outer.sh" /bin/ls

group=qa_one_stack_at_a_time
read -r a b <<<"$(port 2)"
"$slot" qa-up "$tmp/qa1.md" "$tmp/qa1.log" "$(serve "$a")" "$a" && up "$a" || fail "first stack"
expect deny "$slot" '' qa-up "$tmp/qa2.md" "$tmp/qa2.log" "$(serve "$b")" "$b"
grep -q 'one stack at a time' "$tmp/reason" && ! up "$b" || fail "second stack: $(cat "$tmp/reason")"
guard() { local d; d=$(jq -cn --arg c "$1" '{tool_input: {command: $c}}' | "$slot" stack-guard | jq -r .hookSpecificOutput.permissionDecision); echo "${d:-allow}"; }
[ "$(guard 'cd /x && ci/e2e --repeat-each 3')" = deny ] && [ "$(guard './ci/check')" = deny ] || fail "e2e allowed beside a stack"
[ "$(guard 'bash ci/check')" = deny ] || fail "bash ci/check allowed beside a stack"
for c in 'cat ci/e2e.md' 'cargo check' 'cat ci/check' 'git add ci/check' 'grep foo ci/e2e' \
  "ps aux | grep -E 'ci/check|ci/e2e'" 'grep -n "a\|b=" ci/check' 'git commit -m "NOT run (ci/e2e is late)"' \
  "$(printf 'cat >n.md <<EOF\n(ci/check refuses x\nEOF')" 'grep -c "ci/e2e" f'; do [ "$(guard "$c")" = allow ] || fail "guard too wide: $c"; done
for c in 'bash -c "ci/check"' 'bash -lc "ci/e2e"' 'eval "ci/e2e"' '"./ci/check"' 'nohup ci/e2e &' 'timeout 900 ci/e2e' 'env X=1 ci/e2e' \
  "$(printf 'bash <<EOF\nci/e2e\nEOF')" "$(printf 'cat <<EOF | bash\nci/e2e\nEOF')"; do
  [ "$(guard "$c")" = deny ] || fail "run of ci/check allowed beside a stack: $c"
done
expect pass "$slot" '' qa-down "$tmp/qa1.md"
(exec -a ci/check sleep 30) & fake=$!
[ "$(guard 'ci/e2e')" = deny ] || fail "relative ci/check not seen as a stack"
[ "$(guard "cd $tmp/x-worktrees/slot-2 && MBX_DISABLE=1 cargo sqlx prepare --workspace")" = deny ] || fail "sqlx prepare beside a gate"
in_slot() { jq -cn --arg c "$1" --arg w "$tmp/x-worktrees/slot-3/apps/api" '{tool_input: {command: $c}, cwd: $w}' | "$slot" stack-guard; }
for c in 'cargo nextest run -p a' 'mbx gc' 'mbx cargo check' 'cargo +nightly check' 'comply --working-tree .' 'ci/lib/comply-workspace' \
  'env -u A cargo clippy' 'bash -lc "cargo test -p a"'; do
  [ "$(in_slot "$c" | jq -r .hookSpecificOutput.permissionDecision)" = deny ] || fail "compile beside a gate: $c"
done
in_slot 'cargo check' | grep -q 'BLOCKED gate' || fail "compile refusal names no BLOCKED gate"
for c in 'mbx gc --dry-run' 'cargo fmt --all' "git commit -m 'cargo check ok'" 'comply rules x a.rs'; do
  [ -z "$(in_slot "$c")" ] || fail "compile guard too wide: $c"
done
[ "$(guard 'cargo check')" = allow ] || fail "compile outside a loop worktree denied"
echo false >"$tmp/roomy-if"
for c in 'cargo check' 'ci/rust-tests' './ci/lib/comply-added origin/main HEAD'; do [ "$(guard "$c")" = deny ] || fail "compile under 30 GB beside a gate: $c"; done
for c in 'mbx gc' 'mbx gc --dry-run' 'cargo fmt --all' 'cat ci/rust-tests'; do [ "$(guard "$c")" = allow ] || fail "disk guard too wide: $c"; done
[ -z "$(in_slot 'ci/lib/comply-added origin/main HEAD')" ] || fail "comply-added refused in a loop worktree"
echo "[ ! -d $tmp/wts/issue-1 ]" >"$tmp/roomy-if"
[ -z "$(jq -cn '{tool_input: {command: "cargo check"}, cwd: "/a/x-worktrees/issue-3"}' | "$slot" stack-guard)" ] || fail "issue- is no loop worktree"
kill "$fake"; wait "$fake" 2>/dev/null
bash -c 'sleep 30; :' -n ci/check & fake=$!
[ "$(guard 'ci/e2e')" = allow ] || fail "bash -n ci/check seen as a stack"
kill "$fake"; wait "$fake" 2>/dev/null
[ "$(guard 'ci/e2e')" = allow ] || fail "e2e denied with no stack"
[ "$(guard "cd $tmp/x-worktrees/slot-2 && cargo check")" = allow ] || fail "compile denied with no gate"
"$slot" qa-up "$tmp/qa2.md" "$tmp/qa2.log" "$(serve "$b")" "$b" && up "$b" || fail "stack after qa-down"
expect pass "$slot" '' qa-down "$tmp/qa2.md"
# A stack whose process group died no longer holds the lock.
"$slot" qa-up "$tmp/qa1.md" "$tmp/qa1.log" "$(serve "$a")" "$a" && up "$a" || fail "stack again"
kill -9 -- "-$(awk '$1 == "pgid:" { print $2 }' "$tmp/qa1.md")"
for _ in 1 2 3 4 5; do (exec 3<>"/dev/tcp/127.0.0.1/$a") 2>/dev/null || break; sleep 0.5; done
"$slot" qa-up "$tmp/qa2.md" "$tmp/qa2.log" "$(serve "$b")" "$b" && up "$b" || fail "dead stack kept the lock"
expect pass "$slot" '' qa-down "$tmp/qa2.md"

state="$hooks/state.sh"
at() { jq -nr --argjson s "$1" '(now + $s) | todate'; }

group=tick_pause_and_drain
printf '%s\n' "mode: pause-until $(at 3600)" 'slot 1: free' >"$tmp/state.md"
expect deny "$state" '' tick "$tmp/state.md"
grep -q '^paused until ' "$tmp/reason" || fail "$(cat "$tmp/reason")"
printf '%s\n' "mode: pause-until $(at -3600)" 'slot 1: free' >"$tmp/state.md"
expect pass "$state" '' tick "$tmp/state.md"
printf '%s\n' 'mode: drain' "slot 1: #4 build 1 loop-builder since $(at -60) — $tmp/r4" 'slot 2: free' >"$tmp/state.md"
expect deny "$state" '' tick "$tmp/state.md"
[ "$(cat "$tmp/reason")" = draining ] || fail "$(cat "$tmp/reason")"
printf '%s\n' 'mode: drain' 'slot 1: free' 'slot 2: free' >"$tmp/state.md"
expect deny "$state" '' tick "$tmp/state.md"
[ "$(cat "$tmp/reason")" = drained ] || fail "$(cat "$tmp/reason")"
printf '%s\n' 'mode: drain' 'queue: #7 #8 #9' 'done: #7 ✅' 'skip: #9 — x' 'slot 1: free' >"$tmp/state.md"
expect deny "$state" '' tick "$tmp/state.md"
[ "$(cat "$tmp/reason")" = 'undrained: #8' ] || fail "$(cat "$tmp/reason")"
printf '%s\n' 'slot 1: free' >"$tmp/state.md"
expect pass "$state" '' tick "$tmp/state.md"

group=tick_marks_overdue_phase
mkdir -p "$tmp/r1" "$tmp/r2"
printf '%s\n' 'mode: run' "slot 1: #1 ship 2 loop-reviewer since $(at -1200) — $tmp/r1" \
  "slot 2: #2 build 1 loop-builder since $(at -300) — $tmp/r2" \
  "slot 3: #3 build 1 loop-builder done — $tmp/r3" >"$tmp/state.md"
expect pass "$state" '' tick "$tmp/state.md"
expect pass "$state" '' tick "$tmp/state.md"
[ "$(grep -n '🐢' "$tmp/state.md" | cut -d: -f1)" = 2 ] || fail "$(cat "$tmp/state.md")"
grep -q ' 🐢 20/10 min$' "$tmp/state.md" || fail "$(cat "$tmp/state.md")"
[ "$(wc -l <"$tmp/r1/lenteurs.md")" -eq 1 ] || fail "$(cat "$tmp/r1/lenteurs.md")"
[ ! -e "$tmp/r2/lenteurs.md" ] || fail "r2/lenteurs.md"
printf '%s\n' 'mode: drain' "lane: 3 loop-shipper since $(at -1200) — $tmp/r1" >"$tmp/state.md"
expect deny "$state" '' tick "$tmp/state.md"
[ "$(cat "$tmp/reason")" = drained ] && grep -q '^lane: .* 🐢 20/15 min$' "$tmp/state.md" || fail "lane: $(cat "$tmp/state.md")"

group=tick_qa_due_once_a_pass_is_over
mkdir -p "$tmp/closing" "$tmp/x-lane" && printf '%s\n' 'mode: run' 'closing: asked' >"$tmp/state.md"
echo 'check: red: contract' >"$tmp/closing/check-3.log" && echo running >"$tmp/closing/check-4.log" && touch -t 202601010000 "$tmp/closing/check-3.log"
printf '#!/bin/bash\ncat %s 2>/dev/null\n' "$tmp/lane.pid" >"$tmp/bin/pgrep" && chmod +x "$tmp/bin/pgrep"
[ "$("$state" tick "$tmp/state.md")" = 'QA due: pass 3' ] || fail "no QA due after pass 3"
(cd "$tmp/x-lane" && exec sleep 30) & echo $! >"$tmp/lane.pid"
sleep 0.3
[ -z "$("$state" tick "$tmp/state.md")" ] || fail "QA due while the lane's gate runs"
kill "$(cat "$tmp/lane.pid")"; wait 2>/dev/null; rm "$tmp/lane.pid"
echo "slot 1: #closing close loop-shipper since $(at -60) — $tmp/closing" >>"$tmp/state.md"
[ -z "$("$state" tick "$tmp/state.md")" ] || fail "QA due beside its close"
printf '%s\n' 'mode: run' 'closing: asked' >"$tmp/state.md" && touch "$tmp/closing/close.md"
[ -z "$("$state" tick "$tmp/state.md")" ] || fail "QA due after its close.md"
rm -r "$tmp/closing" "$tmp/x-lane" "$tmp/bin/pgrep"

group=tick_records_each_session_once
printf '%s\n' 'slot 1: free' >"$tmp/state.md"
CLAUDE_CODE_SESSION_ID=s1 expect pass "$state" '' tick "$tmp/state.md"
CLAUDE_CODE_SESSION_ID=s1 expect pass "$state" '' tick "$tmp/state.md"
CLAUDE_CODE_SESSION_ID=s2 expect pass "$state" '' tick "$tmp/state.md"
[ "$(grep -c '^session: ' "$tmp/state.md")" = 2 ] || fail "$(cat "$tmp/state.md")"

group=model_mismatch_stops
mkdir -p "$tmp/.claude/agents"
printf '%s\n' --- 'name: loop-orchestrator' 'model: claude-opus-5-5' --- >"$tmp/.claude/agents/loop-orchestrator.md"
printf '%s\n' 'mode: run' >"$tmp/state.md"
expect deny "$state" '' model "$tmp/state.md" claude-sonnet-5-5
[ "$(tail -1 "$tmp/state.md")" = 'stopped: model — serving claude-sonnet-5-5, pinned claude-opus-5-5' ] || fail "$(cat "$tmp/state.md")"
printf '%s\n' 'mode: run' >"$tmp/state.md"
expect pass "$state" '' model "$tmp/state.md" claude-opus-5-5
[ "$(cat "$tmp/state.md")" = 'mode: run' ] || fail "state.md changed on a match"

group=fresh_rereads_changed_only
cp -R "$hooks/.." "$tmp/skill"
export CLAUDE_CODE_SESSION_ID=f1
expect pass "$tmp/skill/hooks/state.sh" '' fresh
expect pass "$tmp/skill/hooks/state.sh" '' fresh
# The copy is as new as the mark: age both, the mark last.
find "$tmp/skill" -type f -exec touch -t 202001010000 {} +
touch -t 202001010100 "$tmp/.claude/run/loop-issues/f1.read"
touch "$tmp/skill/RENDEZVOUS.md"
expect deny "$tmp/skill/hooks/state.sh" '' fresh
[ "$(cat "$tmp/reason")" = "$tmp/skill/RENDEZVOUS.md" ] || fail "$(cat "$tmp/reason")"
expect pass "$tmp/skill/hooks/state.sh" '' fresh

group=count_shows_counter
printf '%s\n' 'mode: run' 'planned: 3 (+1)' 'done: #1 ✅ merged rework' 'done: #2 📝 drafted' >"$tmp/state.md"
[ "$("$state" count "$tmp/state.md")" = 'Compteur : 2 / 4 lots' ] || fail "$("$state" count "$tmp/state.md")"

group=registry_records_and_keeps_entries
mkdir -p "$tmp/lot7" "$tmp/lot8"
printf '%s\n' '## Constats non payés' '- a.sh:3 — x — y' '' '## Autre' '- b.sh:1 — z — w' >"$tmp/lot7/ship-1.md"
printf '%s\n' '## Constats non payés' '- c.sh:5 — u — v' >"$tmp/lot8/ship-2.md"
"$state" merged "$tmp/constats.md" 7 "$tmp/lot7" || fail "merged exit"
"$state" merged "$tmp/constats.md" 8 "$tmp/lot8" || fail "merged exit"
[ "$(cat "$tmp/constats.md")" = "$(printf '%s\n' '- [ ] #7 a.sh:3 — x — y' 'merged #7' '- [ ] #8 c.sh:5 — u — v' 'merged #8')" ] ||
  fail "$(cat "$tmp/constats.md")"

group=registry_never_duplicates
printf '%s\n' '- [x] #7 a.sh:3 — x — y — absent @abc' >"$tmp/closed.md"
for _ in 1 2; do "$state" merged "$tmp/closed.md" 7 "$tmp/lot7" || fail "merged exit"; done
[ "$(grep -c '^- ' "$tmp/closed.md")" -eq 1 ] || fail "$(cat "$tmp/closed.md")"
grep -qF '[ ]' "$tmp/closed.md" && fail "reopened: $(cat "$tmp/closed.md")"
for _ in 1 2; do "$state" merged "$tmp/open.md" 7 "$tmp/lot7" || fail "merged exit"; done
[ "$(grep -c '^- ' "$tmp/open.md")" -eq 1 ] || fail "$(cat "$tmp/open.md")"
printf '%s\n' '- [x] #7 a.sh:3 — x — y — z — absent @abc' >"$tmp/longer.md"
"$state" merged "$tmp/longer.md" 7 "$tmp/lot7" || fail "merged exit"
grep -qFx -- '- [ ] #7 a.sh:3 — x — y' "$tmp/longer.md" || fail "hidden: $(cat "$tmp/longer.md")"

group=registry_audit_due_every_ten
mkdir -p "$tmp/empty"
for i in $(seq 11); do
  [ -n "$("$state" merged "$tmp/cadence.md" "$i" "$tmp/empty")" ] && echo "$i"
done >"$tmp/due"
[ "$(cat "$tmp/due")" = "$(printf '%s\n' 10 11)" ] || fail "audit due after merges: $(cat "$tmp/due")"
echo audited >>"$tmp/cadence.md"
for i in $(seq 12 21); do
  [ -n "$("$state" merged "$tmp/cadence.md" "$i" "$tmp/empty")" ] && echo "$i"
done >"$tmp/due"
[ "$(cat "$tmp/due")" = 21 ] || fail "audit due after reset: $(cat "$tmp/due")"

group=spawn_guard
guard="$hooks/spawn-guard.sh"
spawn() { jq -nc --arg t "$1" --arg p "$2" '{tool_input: {subagent_type: $t, prompt: $p}}'; }
for p in 'run cargo check -p member' 'then `cargo nextest run -p billing`' 'guards: -p api -E x' 'run ci/lib/comply-workspace' 'pnpm -C apps/webapp check'; do
  expect deny "$guard" "$(spawn loop-builder "$p")"
done
for p in 'Report dir: /r/issue-1 — files: comply-triage.md, pack-1.md' 'cargo via mbx, CARGO_TARGET_DIR unset; touched crates: api-key, member' \
  'openapi.json regenerates with `cargo run -p api --bin dump_openapi`.' 'name Rust tests by their full nextest name' \
  'red: `voice_runtime::voice_call::tests::nextest_retry`, `e2e/tests/clippy.spec.ts`'; do
  expect pass "$guard" "$(spawn loop-builder "$p")"
done
expect pass "$guard" "$(spawn loop-mechanic 'cargo check --workspace --all-targets')"
for p in 'Do not run cargo nextest' 'the merged `cargo test -p x` fails on main' '`comply --range` exited 2' 'ENOSPC in the rust clippy/check tail' "the gate's \`pnpm test\` passes" 'fix-22 (comply-workspace)'; do
  expect pass "$guard" "$(spawn loop-builder "$p")"
done
expect deny "$guard" "$(spawn loop-builder 'Do not run the e2e; run `cargo test -p x`')"
expect deny "$guard" "$(spawn loop-builder 'then TZ=UTC vitest run src/x.test.ts')"
expect pass "$guard" "$(spawn loop-builder 'Fact: the widget vitest suite is red on x.test.tsx')"
for p in 'the queue stopped red at `pnpm -C apps/webapp check`.' \
  'removing it fails pnpm check with TS2345) — an FP' 'incl. clippy disallowed_methods on Pool::begin: fix each'; do
  expect pass "$guard" "$(spawn loop-builder "$p")"
done
expect deny "$guard" "$(spawn issue-publisher 'Draft: /r/loop-1/audit-2026-11-15/01-x.md. Label needs-triage only.')"
mkdir -p "$tmp/audit-1" && echo DRAFT-OK >"$tmp/audit-1/review-1.md" && expect pass "$guard" "$(spawn issue-publisher "Draft: $tmp/audit-1/01-x.md. Label needs-triage only.")"
expect pass "$guard" "$(spawn issue-publisher "Drafts dir: $tmp/audit-1/ — files 01-x.md. Label needs-triage only.")"
expect deny "$guard" "$(spawn issue-publisher 'Draft: /r/loop-1/issue-2604/split/a.md. Labels needs-triage.')"

group=builder_no_tests
notests="$hooks/builder-no-tests.sh"
for c in 'cargo t' 'cd x && cargo nextest run -p billing' 'bash -c "pnpm -C apps/webapp test"' 'ci/check' \
  "cargo nextest run -p api -E 'binary(/_unit\$/) | all()'" 'bash ci/check' 'ci/check|tee log' 'nohup ci/check &' \
  'timeout 900 ci/lib/merge' 'TZ=UTC vitest run' 'xargs vitest' 'bash -c "vitest run"' \
  'pnpm exec playwright test tests/a.spec.ts' "$(printf 'bash <<EOF\nvitest run\nEOF')" \
  'bash -lc "vitest run"' 'bash -c -- "vitest run"' 'eval "vitest run"' "eval 'cargo nextest run -p x'" '"./ci/check"' \
  "$(printf 'cat <<EOF | bash\nvitest run\nEOF')"; do
  expect deny "$notests" "$(command_input "$c")"
done
expect deny "$hooks/builder-no-tests.sh" "$(command_input "cargo nextest run -p api -E 'binary(/_unit\$/)' 2>&1 | tail -40")"
for c in 'cargo check -p x --all-targets' 'cargo fmt --all' \
  'cat vitest.config.ts' 'rg ci/check docs/' 'sed -n 1p ci/check' 'git commit -m "fix vitest flake"' \
  'ps aux | grep "playwright test"' "grep -vE 'x|npx playwright' f" 'grep "playwright install" ci/e2e' \
  'cd e2e && pnpm exec playwright test --list tests/a.spec.ts 2>&1 | tail' 'pnpm exec playwright test a.spec.ts --list' \
  'grep -c "ci/check" x' './x.sh "vitest"'; do
  expect pass "$notests" "$(command_input "$c")"
done

group=reds_skip_test_fail
mkdir -p "$tmp/e2e/tests"
printf '%s\n' 'test("a", async () => {' '  test.fail();' '});' 'test("b", () => {});' >"$tmp/e2e/tests/x.spec.ts"
printf '%s\n' '  ✘  1 [c] › tests/x.spec.ts:1:1 › a (1s)' '  ✘  2 [c] › tests/x.spec.ts:4:1 › b (1s)' >"$tmp/e2e.log"
[ "$(timeout 3 "$hooks/reds.sh" "$tmp/reds.seen" "$tmp/e2e" "$tmp/e2e.log" | grep -c '✘')" = 1 ] && grep -q 'x.spec.ts:4:1' "$tmp/reds.seen" ||
  fail "test.fail red not skipped: $(cat "$tmp/reds.seen")"
printf '%s\n' 'test("a", async () => {' '});' 'test.describe("g", () => {' '  test.describe.configure({ mode: "serial" });' '  test.fail();' \
  '  test("b", async () => {});' '  test(' '    "c",' '    async ({' '    }) => {' '      await test.step("s", async () => {});' '    },' '  );' '});' \
  'test("d", async () => {' '  await test.step("s", async () => {});' '  test.fail();' '});' 'test("e", () => {});' \
  'test.fail("f", async () => {});' >"$tmp/e2e/tests/y.spec.ts"
printf '  ✘  1 [c] › tests/y.spec.ts:%s:1 › t (1s)\n' 1 6 7 15 19 20 >"$tmp/e2e-y.log"
[ "$(timeout 3 "$hooks/reds.sh" "$tmp/reds-y.seen" "$tmp/e2e" "$tmp/e2e-y.log" | grep -oE 'y.spec.ts:[0-9]+' | tr '\n' ' ')" = 'y.spec.ts:1 y.spec.ts:19 ' ] ||
  fail "test.fail attribution: $(cat "$tmp/reds-y.seen")"
[ "$(timeout 3 "$hooks/reds.sh" "$tmp/reds-z.seen" "$tmp/none" "$tmp/e2e.log" 2>"$tmp/reason" | grep -c '✘')" = 2 ] && grep -q 'no test.fail masked' "$tmp/reason" ||
  fail "missing e2e dir: $(cat "$tmp/reason")"

echo "hooks: all checks pass"
