#!/usr/bin/env zsh
# Hausverwaltung /cso security audit — local automated 2x/week run.
# Loaded by ~/Library/LaunchAgents/com.hausverwaltung.cso-audit.plist
# Fires Tue + Thu at 02:00 local time.
#
# What it does:
#   1. Sets PATH so claude/gh/pnpm/node are findable from launchd's minimal env
#   2. Refuses to run if ~/hausverwaltung has uncommitted changes (protects in-progress work)
#   3. Hygiene: prunes stale security/audit-* remote branches (merged PRs / reports already on main)
#   4. Creates a fresh worktree at ~/hausverwaltung-security-audit-DATE
#   5. Runs `claude -p "/cso ..."` in non-interactive mode — EVERY run ends in a PR
#      (fixes PR or clean-run docs PR); the merge-train coordinator does the merging.
#   6. Registers the PR in the fleet ledger, notifies via macOS notification,
#      cleans up the worktree afterwards.

set -uo pipefail

# launchd starts with a minimal PATH — restore the user's real one
export PATH="/Users/dan/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"

# Generous timeouts — security audits + `pnpm vitest run` can run long.
# Defaults are 2min / 10min max; raise to 15min default / 60min max so
# long-running tools (vitest, gh pr create against a slow remote, etc.)
# don't get killed mid-run.
export BASH_DEFAULT_TIMEOUT_MS=900000   # 15 min
export BASH_MAX_TIMEOUT_MS=3600000      # 60 min

# Fail-fast on git/curl when the network is flaky — without these, git defaults
# wait ~10 min before timing out (fleet-wide failure pattern on 2026-05-27 at 01:13).
export GIT_HTTP_LOW_SPEED_LIMIT=1000
export GIT_HTTP_LOW_SPEED_TIME=30

REPO="$HOME/hausverwaltung"
DATE=$(date +%Y-%m-%d)
BRANCH="security/audit-$DATE"
WORKTREE_SLUG=$(echo "$BRANCH" | sed 's|/|-|g')
WORKTREE_PATH="$HOME/hausverwaltung-$WORKTREE_SLUG"

notify() {
    # $1 = title, $2 = message, $3 = sound (optional)
    local sound_clause=""
    [ -n "${3:-}" ] && sound_clause=" sound name \"$3\""
    osascript -e "display notification \"$2\" with title \"$1\"$sound_clause" 2>/dev/null || true
}

echo ""
echo "=========================================="
echo "  /cso audit run: $(date -Iseconds)"
echo "=========================================="

# Bail early if GitHub is unreachable (Mac asleep / no wifi / DNS down).
# Without this, git fetch hangs ~10 min before failing. With this, ~5s.
if ! curl -sf --max-time 5 https://api.github.com/zen > /dev/null; then
    echo "Skipped: github.com unreachable (likely no network at this hour)."
    echo "If this keeps happening, run: sudo pmset repeat wakeorpoweron MTWRFSU 00:50:00"
    exit 0
fi

if [ ! -d "$REPO/.git" ]; then
    echo "ERROR: $REPO is not a git repo" >&2
    exit 1
fi

cd "$REPO"

# Skip if the main checkout carries changes OUTSIDE the planning-scratch surface.
#
# Why not a whole-tree check: ~/hausverwaltung is the planning command center
# (CLAUDE.md) — TODOS.md and docs/requirements/ churn there constantly, and a
# forgotten scratch edit skipped 10 of the first 20 runs (04.06.–11.08.2026).
# The audit never reads the working tree anyway: `pnpm worktree:new` branches
# off origin/main, and `git worktree add` works fine against a dirty tree.
#
# Real in-progress work (src/, quadlet/, supabase/migrations/, scripts/, …)
# still skips the run — that protection is the point and stays.
# TODOS.md is anchored ($) so a stray TODOS.md.bak / .orig still skips the run;
# docs/requirements/ stays a prefix because it is a whole directory.
DIRTY=$(git status --porcelain | grep -vE '^.. (TODOS\.md$|docs/requirements/)' || true)
if [ -n "$DIRTY" ]; then
    echo "Skipped: $REPO has uncommitted changes outside the scratch surface."
    echo "$DIRTY"
    exit 0
fi

# Refresh origin/main before branching off it
echo "Fetching origin/main ..."
git fetch origin main

# ------------------------------------------------------------------
# Hygiene: prune stale security/audit-* remote branches.
# Rules (fail-safe — when in doubt, KEEP and log):
#   - open PR on the branch          -> keep (the coordinator owns it)
#   - PR merged                      -> prune (content landed)
#   - branch only adds docs/security/ + changes/ files AND every
#     docs/security/ report already exists on origin/main -> prune
#     (the clean-run report landed via a later collection PR)
#   - anything else (closed-unmerged PR with code changes, unlanded
#     report) -> keep + log loudly for manual review
# ------------------------------------------------------------------
echo "Hygiene: pruning stale security/audit-* remote branches ..."
git fetch origin --prune '+refs/heads/security/audit-*:refs/remotes/origin/security/audit-*' 2>/dev/null || true
for ref in $(git for-each-ref --format='%(refname:short)' 'refs/remotes/origin/security/audit-*'); do
    br=${ref#origin/}
    prstate=$(gh pr list --head "$br" --state all --limit 1 --json state -q '.[0].state' 2>/dev/null || true)
    if [ "$prstate" = "OPEN" ]; then
        echo "  keep  $br (open PR — coordinator owns it)"
        continue
    fi
    if [ "$prstate" = "MERGED" ]; then
        echo "  prune $br (PR merged)"
        git push origin --delete "$br" 2>/dev/null || true
        continue
    fi
    nonreports=$(git diff --name-only "origin/main...$ref" 2>/dev/null | grep -v '^docs/security/' | grep -v '^changes/' || true)
    if [ -n "$nonreports" ]; then
        echo "  KEEP  $br (PR state: ${prstate:-none}; carries non-report changes — REVIEW MANUALLY):"
        echo "$nonreports" | sed 's/^/          /'
        continue
    fi
    missing=""
    for f in $(git diff --name-only "origin/main...$ref" 2>/dev/null | grep '^docs/security/' || true); do
        git cat-file -e "origin/main:$f" 2>/dev/null || missing="$missing $f"
    done
    if [ -z "$missing" ]; then
        echo "  prune $br (report(s) already on main; PR state: ${prstate:-none})"
        git push origin --delete "$br" 2>/dev/null || true
    else
        echo "  keep  $br (unlanded report(s):$missing)"
    fi
done

# Clean up leftovers from a previous failed run (same-day re-attempt)
if [ -d "$WORKTREE_PATH" ]; then
    echo "Removing leftover worktree at $WORKTREE_PATH"
    git worktree remove --force "$WORKTREE_PATH" 2>/dev/null || true
    rm -rf "$WORKTREE_PATH"
fi
if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
    echo "Deleting leftover local branch $BRANCH"
    git branch -D "$BRANCH" || true
fi

echo "Creating worktree on $BRANCH ..."
pnpm worktree:new "$BRANCH" || { echo "ERROR: worktree creation failed"; exit 1; }

cd "$WORKTREE_PATH"

PROMPT="/cso

Run in DAILY mode (8/10 confidence gate). You are in a fresh git worktree on branch $BRANCH at $WORKTREE_PATH — there is no need to create another branch. If you do rename the branch anyway (e.g. a -clean / -fixes suffix), stay in THIS worktree and push exactly ONE branch — the cron detects the final branch automatically.

## What this system is (audit it at ITS threat level, not a generic web app's)

Hausverwaltung is the production system of record for a mid-sized German Hausverwaltung: **~2,000 Liegenschaften / ~100,000 units**, single-customer, real money and real tenant PII. It is NOT a prototype or a small side project. Concretely, a breach here means:

- **Money moves.** EBICS bank access to the customer's Hausbank (DKB), invoice booking + payment (\`src/lib/banking/\`, \`src/lib/approval/\`), Soll-Stellung, Sonderumlage. An auth or approval-binding bypass is a direct path to fraudulent payments.
- **GoBD legal exposure.** Hash-chained, immutable Buchungssätze (\`src/lib/buchhaltung/\`). Anything that lets a caller mutate or re-order booked records is a compliance incident, not just a bug.
- **Tenant + owner PII at scale.** Names, addresses, contracts, phone-call transcripts, HR/personnel files (\`src/lib/personalakte/\`, \`src/lib/telephony/\`). ~100k units of it.
- **Autonomous AI agents hold real write capabilities.** 8 OpenClaw agents are granted 20 capability domains and call them unattended. Prompt-injected or over-granted agents are a first-class threat model here, not a hypothetical.
- **A native iOS app (HomeClaw) is in real use.** Its client code lives in a SEPARATE repo (\`~/hausverwaltung-ios\`) that is NOT in this worktree — do not report on code you cannot read. What IS in scope, and what you must audit, is the **server side of it: the mobile API door** (\`src/lib/mobile/\`, routes under \`src/app/api/mobile/\`). Read \`src/lib/mobile/CLAUDE.md\` first. This door is the single most exposed authenticated surface in the system: it is **self-authed per Supabase user-JWT bearer and deliberately SKIPS the cookie middleware on every host**, and its \`app.houseclaw.de\` host sits OUTSIDE the Cloudflare Access gate that double-protects the dashboard. The dashboard's two-layer assumption (CF Access + Supabase) does NOT hold here — one stolen phone token is the whole threat model. Judge every mobile route on that basis: per-user rate limits (never IP — CF fronts everything), \`mobile_access_log\` coverage on PII reads, \`maxBodyBytes\`, and denied ≡ missing with no existence oracle.

**Scale rule:** this codebase must hold at 100,000 units. A missing \`LIMIT\`, an unbounded candidate list, or an unindexed scan on a user-reachable path is a **denial-of-service finding**, not a perf nit — report it as such.

## Grounding — do this BEFORE scanning (do not skip, do not skim)

Read these first so findings are grounded in the real architecture and you don't re-report known, deliberate design:

1. \`ARCHITECTURE.md\` — system picture + capability pattern + module map.
2. \`docs/designs/security-architecture.md\` — **the** threat model, topology, recovery playbook. Findings that contradict it need to say so explicitly.
3. \`docs/designs/capability-pattern.md\` + \`src/lib/capabilities/registry-list.ts\` — the agent capability surface. The grant comments carry the *reason* for each grant AND each deliberate non-grant; read them before calling a grant wrong.
4. \`src/lib/auth/CLAUDE.md\` + \`src/lib/auth/access-context.ts\` — multi-PM scoping. \`effectiveLiegenschaftSql\` is THE security predicate; the service-role connection bypasses RLS, so the app layer is the only enforcement.
5. \`src/lib/approval/CLAUDE.md\` + \`src/lib/banking/CLAUDE.md\` — the ONE-Ja approval binding (\`previewHash\`) and the payment path.
6. \`docs/PRD.md\` ADR log — decisions that look wrong out of context are often deliberate; cite the ADR if you still think it's wrong.
7. Prior reports in \`docs/security/audit-*.md\` — **audit the DELTA.** Do not re-report an already-documented accepted risk as new; if a prior finding regressed, say 'REGRESSION' and name the report.
8. Prior audit PRs that were CLOSED without merging: run \`gh pr list --state closed --search 'security automated audit' --limit 10 --json number,title,mergedAt\` — a PR with \`mergedAt: null\` was closed unmerged, and its findings are STILL OPEN unless a docs/security report says otherwise. Re-verify those findings against current main; re-report any that still hold, marked 'REOPENED from PR #N'.
9. Skim \`docs/requirements/\` frontmatter (65 captures) for planned/unbuilt surfaces — do NOT report missing controls on features that do not exist yet (tenant portal, dunning). Flag them only as 'ship-blocker for when this lands'.

## Highest-value attack surfaces here (weight your effort toward these)

- **Auth + multi-PM scoping** — any route/action/core reachable without \`requireAdmin()\` / \`requireLiegenschaftAccess\` / \`requireTicketAccess\` / \`requireBelegAccess\`; any cross-Liegenschaft leak; any place denied ≠ missing (existence leak).
- **Agent capability routes** (\`/api/<domain>/agent\`, \`createAgentCapabilityRoute\`) — bearer handling, Zod completeness, prototype pollution, an agent reaching a domain it was never granted, or a core registered without the guard its UI wrapper has.
- **Approval-gate integrity** — can the ONE Ja be replayed, re-bound to different content, or satisfied without \`verifyApprovalBinding\`? \`destructive: true\` is only a doc marker — the real gate is the previewHash binding.
- **The public / CF-Access-free edges** — the meeting-token-authed owner portal \`(portal)/\`, the apex \`/api/integrations/callback\` slice, and every webhook (Telnyx, Microsoft Graph, Resend): signature verification, token entropy, replay, rate limits, IDOR.
- **The iOS mobile door** (\`/api/mobile/*\`) — treat as its own surface, weighted high per the framing above. Specifically: every route reached through \`createMobileRoute\` with the right \`requireMobileUser\` vs \`requireMobileOperator\` guard; a mobile route whose scoping predicate DIVERGES from the web core it wraps (the door reuses \`accessScopeCondition\` / \`contactVisibleInScope\` — a route that skips them is the bug); unbounded \`limit\` params; PII reads missing from the rate-limit budget or the access log; and \`liegenschaftId\`-style filter params validated only as UUID FORM but never checked against the caller's own scope. That last one is a KNOWN open gap on \`GET /api/mobile/contacts\` (tracked as TODO #P0, deliberately not shipped) — do not re-report it as new, but DO report any *other* route sharing the pattern, and flag it as REGRESSION if the tracked one silently widened.
- **Prompt-injection → capability chain** — tenant emails, ticket text, uploaded documents and call transcripts all reach agents that hold write capabilities. Trace whether attacker-controlled text can reach a destructive \`hv call\` without a human gate.
- **GoBD immutability** — any write path that can UPDATE/DELETE a booked Buchungssatz or break the hash chain.
- **Secrets** — tracked \`.env\`, hardcoded keys, secrets in logs/error payloads/agent transcripts, \`NEXT_PUBLIC_*\` holding anything server-only.
- **SQL** — \`sql.raw\` / \`execute\` with anything not a literal, and Drizzle predicates built from user input.

Report a finding only if you can name the concrete path an attacker takes (entry point → missing control → impact). 'This looks unsafe' without a reachable path does not meet the 8/10 gate.

## After the audit — EVERY run ends in a PR (the merge-train coordinator does the merging, never merge yourself)

If 8/10+ findings exist:
- Fix each with a minimal, root-cause-first change. When fixing one instance, grep for the same pattern elsewhere — fix all of them, not just the flagged line.
- Verify: \`pnpm vitest run\` and \`pnpm lint\` must pass before opening the PR.
- Write the REQUIRED changeset \`changes/security-audit-$DATE-fixes.md\` (frontmatter \`bump: fix\`; body: \`### Fixed\` bullets in repo-CHANGELOG style, one per finding). release-guards rejects a PR without exactly one changeset. Never touch VERSION, package.json's version, or CHANGELOG.md.
- Commit per finding (or grouped by shared root cause). Clear messages.
- Push the branch.
- Open a PR via \`gh pr create\` titled 'security: automated audit fixes ($DATE)'. Body: one section per finding (severity, file:line, fix, why the fix is correct), a Verification section listing what you ran, and a footer 'Opened by local automated security cron (com.hausverwaltung.cso-audit) — merge via the merge-train coordinator after human review, never manually.'

If NO 8/10+ findings:
- Write a brief clean-run report to docs/security/audit-$DATE.md (what you checked, scope, any 7-or-below issues worth tracking).
- Write the REQUIRED changeset \`changes/security-audit-$DATE.md\` (frontmatter \`bump: fix\`; body: one \`### Added\` bullet noting the clean-run audit report). Never touch VERSION, package.json's version, or CHANGELOG.md.
- Commit, push, and open a PR via \`gh pr create\` titled 'docs(security): automated audit $DATE — clean run'. Body: scope + what you checked, footer as above. Clean-run reports MUST land on main via this PR — that is how the next audit's delta-grounding (step 7) can see them; a pushed branch without a PR strands the report forever.

CRITICAL findings (active credential leak, RCE, auth bypass, RLS bypass): tag PR title with [URGENT] and include 'DO NOT MERGE WITHOUT IMMEDIATE REVIEW' in the body.

Safety rails (non-negotiable):
- Never use --no-verify on commits.
- Never force push.
- Never commit directly to main.
- Never merge the PR yourself — the merge-train coordinator owns merging.
- Never delete files unless removal IS the fix and the file is genuinely dead code.
- Never commit secrets, even redacted, to the audit report.

End with one paragraph: branch name, PR URL, finding count by severity, anything notable."

# --dangerously-skip-permissions is needed because the cron is unattended.
# The agent is fenced by the prompt's safety rails above.
CLAUDE_OUT=$(mktemp)
"$HOME/.local/bin/hausverwaltung-claude-run.sh" "$CLAUDE_OUT" --dangerously-skip-permissions -p "$PROMPT"
EXIT_CODE=$?
cat "$CLAUDE_OUT"; rm -f "$CLAUDE_OUT"

# The agent may have renamed the branch (-clean / -fixes suffix) — detect the
# final branch from the worktree BEFORE removing it.
FINAL_BRANCH=$(git -C "$WORKTREE_PATH" branch --show-current 2>/dev/null)
FINAL_BRANCH=${FINAL_BRANCH:-$BRANCH}

# ------------------------------------------------------------------
# Post-run: hand the PR to the coordination layer.
#   - fleet ledger entry (so /fleet-status + the merge-train see it)
#   - macOS notification (louder for [URGENT])
# ------------------------------------------------------------------
PR_NUM=$(gh pr list --head "$FINAL_BRANCH" --state open --limit 1 --json number -q '.[0].number' 2>/dev/null || true)
PR_TITLE=$(gh pr list --head "$FINAL_BRANCH" --state open --limit 1 --json title -q '.[0].title' 2>/dev/null || true)
PR_URL=$(gh pr list --head "$FINAL_BRANCH" --state open --limit 1 --json url -q '.[0].url' 2>/dev/null || true)

if [ -n "$PR_NUM" ]; then
    echo "PR #$PR_NUM opened on $FINAL_BRANCH: $PR_URL"
    (cd "$REPO" && pnpm -s fleet register --branch "$FINAL_BRANCH" --pr "$PR_NUM" --status pr_open --actor cso-audit) 2>/dev/null \
        || (cd "$REPO" && pnpm -s fleet set "$FINAL_BRANCH" --pr "$PR_NUM" --status pr_open --actor cso-audit) 2>/dev/null \
        || echo "Warning: fleet ledger registration failed (non-fatal)"
    case "$PR_TITLE" in
        *URGENT*)
            notify "CSO-Audit $DATE — URGENT" "PR #$PR_NUM braucht SOFORT Review: $PR_TITLE" "Basso"
            ;;
        *)
            notify "CSO-Audit $DATE" "PR #$PR_NUM wartet auf den Merge-Train: $PR_TITLE" "Glass"
            ;;
    esac
else
    echo "WARNING: no open PR found on $FINAL_BRANCH — the run violated the every-run-ends-in-a-PR contract."
    notify "CSO-Audit $DATE — kein PR" "Lauf endete ohne PR (Branch $FINAL_BRANCH) — Log prüfen." "Basso"
fi

echo "Cleaning up worktree ..."
cd "$REPO"
pnpm worktree:rm "$FINAL_BRANCH" --force 2>&1 || pnpm worktree:rm "$BRANCH" --force 2>&1 || {
    echo "Warning: pnpm worktree:rm failed — falling back to git worktree remove"
    git worktree remove --force "$WORKTREE_PATH" 2>/dev/null || true
}
# The worktree is gone but the branch + PR live on — clear the ledger's worktree claim.
[ -n "$PR_NUM" ] && (cd "$REPO" && pnpm -s fleet set "$FINAL_BRANCH" --worktree none --actor cso-audit) 2>/dev/null || true

echo "Run complete: exit=$EXIT_CODE  finished=$(date -Iseconds)"
exit $EXIT_CODE
