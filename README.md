# autonomous-background-agents

A fleet of **autonomous background agents** that operates a production platform ([Hausverwaltung](https://github.com/patzaa/Hausverwaltung) — a German property-management system) from a single Mac. Each agent is a script driven by **macOS launchd** (`launchagents/*.plist`), many of them delegate judgment calls to a headless **Claude Code** session (`claude -p`), and every run appends to its own log under `~/Library/Logs/hausverwaltung-*.log`.

Monitored live with [agenttop](https://github.com/patzaa/Agenttop) — an htop-style terminal dashboard for launchd agents + Claude token spend.

> **Status, December 2026.** This README describes the fleet as it runs today. The code in `bin/`, `lib/` and `launchagents/` is a **snapshot from 2 September 2026**: the live scripts have moved to a private repository and have changed since. Read the code as a reference for the patterns, not as the current implementation.

## The fleet

| Agent | Schedule | What it does | Code here |
|---|---|---|---|
| `agent-script-audit` | Sun, Mon, Wed, Fri 01:00 | Runs the governance guards, reads recent agent traces, and builds and tests clear, read-only capabilities. Anything that writes data or needs a migration is only proposed. Ends in a ready PR. | September snapshot |
| `openclaw-ui-watch` | Mon 02:00 | Weekly watch of upstream OpenClaw for changes that affect the platform. | September snapshot |
| `cso-audit` | Tue, Thu 02:00 | Security audit of the platform in a fresh worktree. Every run ends in a PR. | September snapshot |
| `observer` | Wed 03:00 | Watches the other agents: classifies each one's health from its log, trims oversized logs, reloads jobs that dropped out of launchd, and escalates the rest. Deterministic, no Claude call. | September snapshot |
| `coverage-audit` | Sun, Wed 03:00 | Test-coverage and test-quality audit; writes missing tests where that is safe. | September snapshot |
| `worktree-cleaner` | daily 03:30 | **Reports** idle worktrees with their merge proof. It no longer ships, merges or removes them. Deletes only local branches proven merged; remote branches are listed, never deleted. | September snapshot, which still auto-ships and deletes |
| `rechts-monitor` | every two weeks, Mon 06:00 | Checks for relevant legal changes and opens a draft PR with open questions. | not published |
| `sicherheits-melder` | daily 07:15 | Compares pinned components with new releases and security advisories. Reports only, never opens a PR. | not published |
| `audit-health` | Mon 08:00 | Weekly digest: audit PRs that are open too long, duplicate and outdated issues. | September snapshot |

### Retired

`deploy-validate` and `openclaw-upgrade-validate` were switched off for good in November 2026. **Do not load their plists.** They built on the production host; builds and smoke tests now belong to CI, and upstream upgrades go through a human-approved PR.

### What changed since the snapshot

- **Agents never merge.** The July self-merge authorization is withdrawn. An agent finishes with a ready PR or a finding, and a single coordinator decides what lands.
- **Agents report to one place.** Results go to a coordinator's inbox as well as to macOS notifications, so a finding does not depend on someone seeing a popup.
- **Cleanup became reporting.** Removing worktrees and remote branches is no longer an unattended decision.

## Shared infrastructure (as of the snapshot)

- **`bin/hausverwaltung-notify.sh` + `bin/hausverwaltung-notify-open.sh`** — clickable macOS notifications (terminal-notifier). When an agent fails, needs input, or finishes something worth reviewing, it posts a notification; **clicking it opens a new terminal pane via [herdr](https://github.com/patzaa/herdr) running an interactive Claude Code session in the affected directory, pre-seeded with the full context prompt** — you land directly in a session that already knows what went wrong and can work the problem from there. herdr's CLI can launch panes/tabs programmatically over its unix socket, so the whole jump — notification → new terminal → contextualized Claude session — is one click. (Fallback without herdr: a plain Terminal.app window.)
- **`lib/hausverwaltung-openclaw-sentinels.sh`** — deterministic breakage sentinels: asserts our hardcoded OpenClaw contract (protocol version, RPC names, gateway CLI flags) against any upstream ref.
- **`lib/hausverwaltung-openclaw-security.sh`** — upstream advisory/CVE/security-commit watch against the pinned image, de-duped per finding.
- **`lib/hausverwaltung-vps-validate.sh`** / **`lib/hausverwaltung-validate-local.sh`** — build/boot/health/teardown primitives for the VPS and local podman validate stacks.
- **`lib/openclaw-approve.cjs`** — programmatic OpenClaw device-pairing approval for freshly booted validate gateways.

## Design principles

1. **Read-only by default, gated writes.** Agents file issues and PRs and never merge them. Destructive steps need code-level proof and stay local and reversible (see worktree-cleaner).
2. **Don't trust status — prove it.** Merge state is proven in git content, upstream contract drift is asserted with sentinels at the exact ref, a WS probe does a real protocol negotiation because boot-smoke doesn't catch protocol bumps.
3. **Infra failure ≠ product failure.** A Claude usage limit or network blip aborts a run cleanly (retry next schedule) instead of filing a misleading BLOCKED issue; state (like the last-evaluated SHA) only advances on success.
4. **Every run is auditable.** One log per agent under `~/Library/Logs/`, one outcome line per run, de-duped GitHub issues per finding signature.
5. **When a human is needed, bring the human to the context** — clickable notification → herdr pane → seeded Claude session, not a bare error line in a log nobody reads.

## Layout & install

These steps install the September snapshot, including behaviour that has since been withdrawn (see above). Read each script before loading it, and adapt the paths, which are specific to one Mac.

```
bin/           → ~/.local/bin/          (agent entry points + notify helpers)
lib/           → ~/.local/lib/          (shared sourced libraries)
launchagents/  → ~/Library/LaunchAgents/ (launchd schedules)
```

```sh
cp bin/* ~/.local/bin/ && chmod +x ~/.local/bin/hausverwaltung-*
cp lib/* ~/.local/lib/
# one agent at a time, never deploy-validate or openclaw-upgrade-validate
agent=observer
cp launchagents/com.hausverwaltung.$agent.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.hausverwaltung.$agent.plist
```

Requirements: macOS, zsh, `git`, `gh` (authed), `claude` (Claude Code CLI), `podman`, `terminal-notifier` (`brew install terminal-notifier`), [herdr](https://github.com/patzaa/herdr) for click-to-session, tailnet access to the VPS for the validate agents.

The live scripts are maintained in a private repository, so this one is no longer a synced mirror.

## License

MIT — see [LICENSE](LICENSE).
