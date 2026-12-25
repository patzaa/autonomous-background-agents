#!/usr/bin/env zsh
# HISTORICAL — this repo is no longer a synced mirror. The canonical scripts live
# in a private repo; running this would stage them for a PUBLIC one.
# Do not run it without reviewing every file it stages.
set -euo pipefail
cd "$(dirname "$0")"

cp ~/.local/bin/hausverwaltung-*.sh bin/
cp ~/.local/lib/hausverwaltung-*.sh ~/.local/lib/openclaw-approve.cjs lib/
cp ~/Library/LaunchAgents/com.hausverwaltung.*.plist launchagents/

git add -A
if git diff --cached --quiet; then
    echo "No changes."
else
    git status --short
    echo "Staged — commit with: git commit -m 'sync: <what changed>'"
fi
