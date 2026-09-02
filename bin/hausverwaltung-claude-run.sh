#!/usr/bin/env zsh
# claude-Wrapper für die Agenten-Flotte: Modell-Fallback auf Opus.
# Usage: hausverwaltung-claude-run.sh <outfile> <claude-args...>
#
# Läuft claude mit dem Session-Default (Fable). Schlägt der Lauf fehl, WEIL
# das Abo-Modell nicht verfügbar ist (Usage-Limit erreicht / overloaded),
# wird GENAU EINMAL mit --model opus wiederholt (Dan, 2026-07-16: "wenn
# fable nicht verfügbar dann auf opus switchen").
#
# Der Retry ÜBERSCHREIBT das Outfile (mit Marker-Zeile): die Aufrufer greppen
# das Outfile auf Infra-Fehlermuster ("usage limit", …) — bliebe die
# Limit-Zeile von Versuch 1 stehen, würde ein ERFOLGREICHER Opus-Retry
# fälschlich als Infra-Abbruch gewertet. Der Marker vermeidet die Muster.
set -u
OUT="${1:?usage: hausverwaltung-claude-run.sh <outfile> <claude-args...>}"
shift

# SUBSCRIPTION-GARANTIE (Dan, 2026-07-16): Flotten-Agenten laufen IMMER auf
# dem claude.ai-Abo-Login, nie auf API-Credits. Ein geerbter API-Key (launchd
# setenv, vps_load_env exportiert die App-.env, …) hätte sonst Vorrang —
# genau so ist der Release-Notes-Review am 16.07. an "Credit balance is too
# low" gestorben. Hier zentral entschärft, egal was die Umgebung mitbringt.
unset ANTHROPIC_API_KEY 2>/dev/null
unset ANTHROPIC_AUTH_TOKEN 2>/dev/null

# ABO-ROTATION (Dan, 2026-07-27): Die 3 HV-Abos liegen in getrennten Config-Dirs
# (~/.claude-hv1..3), jedes mit EIGENEM Keychain-Eintrag — ein /login auf Abo B
# überschreibt Abo A also nicht mehr. Welches gerade aktiv ist, steht in
# ~/.claude-active-profile (umschalten: `hv-use N`).
#
# Muss HIER passieren: launchd startet `/bin/zsh -c`, also non-interactive UND
# non-login — weder .zshrc noch .zshenv werden gelesen, der Flotten-Job sähe die
# Rotation sonst nie. Absoluter Pfad, weil launchd nur eine minimale PATH mitbringt.
# Fällt der Resolver aus, bleibt CLAUDE_CONFIG_DIR ungesetzt → Default-Profil
# ~/.claude mit seinem Alt-Login: degradiert, aber läuft.
# PRE-FLIGHT (Dan, 2026-07-27): Bevor überhaupt gestartet wird, prüfen, ob das
# aktive Abo noch Kontingent hat — `hv-use auto` bleibt stehen, wenn ja, und
# rotiert sonst auf das am wenigsten ausgelastete. Die Zahlen dafür kommen
# GRATIS aus Claude Codes eigenem Statusline-Payload (hv-statusline schreibt sie
# nach ~/.claude-usage/), NICHT aus einem API-Call. Damit kostet ein erschöpftes
# Abo keinen Fehllauf mehr — die Rotation weiter unten bleibt nur noch Fallback
# für den Fall, dass keine Messwerte vorliegen (z.B. `claude -p` rendert keine
# Statusline, ein reiner Flotten-Tag liefert also keine frischen Zahlen).
if [ -x "$HOME/.local/bin/hv-use" ]; then
    "$HOME/.local/bin/hv-use" auto >/dev/null 2>&1 || true
fi

if [ -x "$HOME/.local/bin/claude-profile-resolve" ]; then
    # cwd-Argument fest auf $HOME: die Flotte ist immer HV, nie UTUM.
    export CLAUDE_CONFIG_DIR="$("$HOME/.local/bin/claude-profile-resolve" "$HOME")"
fi

# "overloaded" ist Server-Kapazität (ein Abo-Wechsel hilft NICHT), ein Usage-Limit
# klebt am Konto (ein Abo-Wechsel hilft SEHR). Deshalb zwei Muster: das Modell-
# Fallback greift bei beidem, die Abo-Rotation NUR beim kontogebundenen Limit.
LIMIT_RE="reached your .* limit|usage limit|session limit|hit your .* limit"
UNAVAIL_RE="${LIMIT_RE}|overloaded"

claude "$@" < /dev/null > "$OUT" 2>&1
rc=$?

if [ "$rc" -ne 0 ] && grep -qiE "$UNAVAIL_RE" "$OUT"; then
    {
        echo "(⤷ Standard-Modell nicht verfügbar — Retry mit --model opus)"
        claude --model opus "$@" < /dev/null 2>&1
    } > "$OUT"
    rc=$?
fi

# ABO-ROTATION BEI USAGE-LIMIT (Dan, 2026-07-27): Ist auch nach dem Opus-Retry
# noch ein KONTO-Limit im Outfile, ist dieses Abo für die Woche durch. Dann auf
# das nächste eingeloggte Abo wechseln und neu versuchen. `hv-use next` springt
# über Profile OHNE Login (die würden nur ein Login-Prompt statt eines Limits
# liefern) und liefert Exit 3, wenn kein weiteres Abo mehr übrig ist — das
# beendet die Schleife. Maximal N_PROFILES-1 Rotationen, jedes Abo also 1×.
#
# Die Rotation ist ABSICHTLICH persistent (schreibt ~/.claude-active-profile):
# der nächste Cron-Lauf und jede neue Shell starten dann direkt auf dem Abo, das
# noch Kontingent hat. Laufende interaktive Sessions behalten ihre Credentials.
rotations=0
while [ "$rc" -ne 0 ] && [ "$rotations" -lt 2 ] && grep -qiE "$LIMIT_RE" "$OUT"; do
    # Das gerade gescheiterte Abo als erschöpft vermerken — mit der Reset-Zeit aus
    # der Limit-Meldung, sonst mit Default-Fenster. Sonst würde die nächste
    # Rotation direkt wieder darauf zurückspringen.
    "$HOME/.local/bin/hv-cooldown" note "$CLAUDE_CONFIG_DIR" "$OUT" >/dev/null 2>&1 || true
    "$HOME/.local/bin/hv-use" next >/dev/null 2>&1 || break
    rotations=$(( rotations + 1 ))
    export CLAUDE_CONFIG_DIR="$("$HOME/.local/bin/claude-profile-resolve" "$HOME")"
    echo "[$(date -Iseconds)] usage limit — rotating to $CLAUDE_CONFIG_DIR (attempt $rotations)" >&2
    {
        echo "(⤷ Usage-Limit erreicht — Retry auf Abo $CLAUDE_CONFIG_DIR)"
        claude "$@" < /dev/null 2>&1
    } > "$OUT"
    rc=$?
done

exit $rc
