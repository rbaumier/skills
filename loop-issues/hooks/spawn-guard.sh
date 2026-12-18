#!/bin/bash
# PreToolUse hook (Agent): a phase prompt never names a gate.
# The brief owns each phase's gate scope; the prompt hands facts.
input=$(cat)
case $(jq -r '.tool_input.subagent_type // empty' <<<"$input") in
  loop-builder | loop-shipper | loop-reviewer | loop-contract-reviewer) ;;
  issue-publisher)
    p=$(jq -r '.tool_input.prompt // empty' <<<"$input")
    for d in $(grep -oE '(/[^[:space:]`"()]+)+' <<<"$p" | sed -E 's#/[^/]*$##' | sort -u); do grep -lq DRAFT-OK "$d"/review-*.md 2>/dev/null && exit 0; done
    echo "Refused: issue-publisher without a reviewed draft: its drafts dir holds a \`DRAFT-OK\` review-<c>.md (/issue step 2)." >&2; exit 2 ;;
  *) exit 0 ;;
esac
# Codegen (`cargo run … --bin`), a quoted test identifier and a cited red or lint name no gate.
gate=$(jq -r '.tool_input.prompt // empty' <<<"$input" |
  perl -pe 's/cargo +run\b[^`\n;&|]*--bin +[\w-]+//g; s/`[^`\s]*(?:::|\.(?:spec|test)\.)[^`\s]*`//g;
    s/\bred at *`[^`]*`//g; s/\bfails +(?:pnpm|cargo|vitest|nextest)\b[^.;,\n)]*//g; s/\bclippy(?:::| +)[a-z]+_[a-z_]+//g;
    s/`[^`]*`[^.;,:()\n`—]{0,40}?\b(?:(?:is|was)\s+(?:red|killed)|fail(?:s|ed)|exited)\b//g; s/\brefused\s+`[^`]*`//g; s/\b(?:comply-workspace|comply|clippy)\s+findings?\b//g; s/\b[Dd]o not run\b[^.;\n]*//g; s/\bthe gate.s\s+`[^`]*`//g; s/\((?:comply-workspace|comply|clippy)\)//g; s/\bclippy\/check\b//g' | grep -oE \
  -e 'cargo +(check|clippy|nextest|test)' -e 'nextest +(run|r)([^[:alnum:]_]|$)' -e '-p +api([^-[:alnum:]_]|$)' \
  -e 'comply(-workspace)? +-' -e 'comply-workspace' -e 'clippy' \
  -e 'pnpm( +-C +[^ ]+)? +(check|test|lint)' -e 'vitest +(run|related)' | head -1)
[ -z "$gate" ] && exit 0
echo "Refused: the prompt names a gate (\`$gate\`). The brief owns each phase's gate scope: hand facts and the brief's path only. A lane red goes to a fix lot; a lesson that changes a gate goes to /reflect on the brief." >&2
exit 2
