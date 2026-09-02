#!/usr/bin/env zsh
# Click-handler for hausverwaltung-notify.sh — invoked by terminal-notifier
# when the user clicks a notification. Opens a herdr pane running an
# interactive `claude` session in the given cwd, seeded with the prompt that
# was persisted at notify time, so the user lands directly in a session that
# already knows the context. Falls back to Terminal.app without herdr.
#
# Usage: hausverwaltung-notify-open.sh <cwd> [prompt-file]
set -u
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

CWD="${1:-$HOME/hausverwaltung}"
PROMPT_FILE="${2:-}"
PROMPT=""
[ -n "$PROMPT_FILE" ] && [ -f "$PROMPT_FILE" ] && PROMPT="$(cat "$PROMPT_FILE")"

# Abo-Profil (siehe hausverwaltung-claude-run.sh): `herdr agent start -- claude`
# EXECT claude direkt, ohne Shell — die .zshrc-Auflösung greift hier also NICHT.
# Deshalb explizit per `env` durchreichen. Ohne Resolver: leer lassen → Default-Profil.
CC_ENV=()
if [ -x "$HOME/.local/bin/claude-profile-resolve" ]; then
    CC_ENV=(env "CLAUDE_CONFIG_DIR=$("$HOME/.local/bin/claude-profile-resolve" "$CWD")")
fi

if command -v herdr >/dev/null 2>&1; then
    # Agent names must be unique across the whole herdr session — a fixed
    # name fails with agent_name_taken once any other pane uses it.
    NAME="notify-$(date +%s)-$$"
    if [ -n "$PROMPT" ]; then
        herdr agent start "$NAME" --cwd "$CWD" -- "${CC_ENV[@]}" claude "$PROMPT" && exit 0
    else
        herdr agent start "$NAME" --cwd "$CWD" -- "${CC_ENV[@]}" claude && exit 0
    fi
fi

# Fallback: plain Terminal.app window (prompt must be typed manually).
# CWD travels as an argv item and is quoted BY AppleScript (`quoted form of`)
# — never interpolated into the script source, so it can't break or inject.
/usr/bin/osascript - "$CWD" <<'EOF'
on run argv
    tell application "Terminal"
        activate
        do script "cd " & quoted form of (item 1 of argv) & " && claude"
    end tell
end run
EOF
