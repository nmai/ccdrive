#!/usr/bin/env bash
# Verification for ccdrive's verbs against a stand-in Claude — start, list,
# send, interrupt, dialog, answer and stop.
#
#   ./test/drive.sh          run every check
#   ./test/drive.sh -v       also print each check as it passes
#
# ---------------------------------------------------------------------------
# THE SAFETY RULE THIS FILE EXISTS TO OBEY
#
# On 2026-08-28 a harness for this tool pointed at a private tmux server with
# TMUX_TMPDIR, a later step unset it, and a bare `tmux kill-server` in an EXIT
# trap inherited the default socket and killed all 15 live Claude sessions on
# the machine. It is in docs/field-notes.md as the reason destructive tmux
# commands must name their target.
#
# This harness cannot make that mistake, and not because it is careful:
#
#   * ccdrive is run with a PATH whose first entry holds a `tmux` shim that execs
#     the real tmux with `-S "$SOCK"` prepended. The code under test therefore
#     has no way to reach the default server, whatever the environment says.
#     A missing socket variable makes the shim exit non-zero rather than fall
#     back to a default.
#   * every tmux call in this file names -S "$SOCK" itself.
#   * the EXIT trap refuses to kill anything unless $SOCK is still the path this
#     script created. The guard is on the socket, not on a flag.
# ---------------------------------------------------------------------------
set -uo pipefail

CCDRIVE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/ccdrive"
FAKE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fake-claude.bash"
VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

# The socket lives under a short path on purpose: a unix socket path is capped
# at 108 bytes (sun_path), and tmux answers a longer one with "File name too
# long", which reads like a ccdrive bug and is not. TMPDIR is honoured when it is
# short enough and abandoned when it is not.
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ccdrive-drive.XXXXXX")"
if ((${#ROOT} > 60)); then rm -rf "$ROOT"; ROOT="$(mktemp -d /tmp/ccdrive-drive.XXXXXX)"; fi
SOCK="$ROOT/s"
BIN="$ROOT/bin"
SHIM="$ROOT/shim"
REG="$ROOT/claude/sessions"
mkdir -p "$BIN" "$SHIM" "$REG"

REAL_TMUX="$(command -v tmux)" || { echo "no tmux"; exit 1; }

cleanup() {
  # Guarded on the socket path this run created. An unset or rewritten SOCK
  # kills nothing at all — the failure mode is a leaked private server, which
  # costs a few megabytes, rather than someone else's sessions.
  if [[ -n "${SOCK:-}" && "$SOCK" == "$ROOT/s" && "$ROOT" == */ccdrive-drive.* ]]; then
    "$REAL_TMUX" -S "$SOCK" kill-server 2>/dev/null
  fi
  [[ -n "${ROOT:-}" && "$ROOT" == */ccdrive-drive.* ]] && rm -rf "$ROOT"
}
trap cleanup EXIT

cat > "$SHIM/tmux" <<EOF
#!/usr/bin/env bash
# Every tmux the code under test runs, pinned to the private server.
[[ -S "$SOCK" || ! -e "$SOCK" ]] || { echo "shim: \$SOCK is not a socket" >&2; exit 1; }
# One line per paste, so a test can count the pieces a send went in as. The
# stand-in's log cannot: its reader merges every write into one byte stream.
[[ "\$1" == paste-buffer ]] && echo paste >> "$ROOT/pastes"
# And an event stream the read-back checks read in order: every staged piece's
# length in characters, and every send-keys with its keys. The piece is held in
# a variable with a sentinel so a trailing newline survives the round trip.
if [[ "\$1" == load-buffer ]]; then
  data="\$(cat; printf x)"; data="\${data%x}"
  printf 'piece %s\n' "\$(printf '%s' "\$data" | LC_ALL=C.UTF-8 wc -m)" >> "$ROOT/events"
  printf '%s' "\$data" | "$REAL_TMUX" -S "$SOCK" "\$@"
  exit
fi
[[ "\$1" == send-keys ]] && echo "keys \${*:2}" >> "$ROOT/events"
exec "$REAL_TMUX" -S "$SOCK" "\$@"
EOF
chmod +x "$SHIM/tmux"

# The stand-in Claude: a symlink to bash, so /proc/<pid>/comm reads "claude"
# and ccdrive's process-tree walk finds it. A script with a shebang would report
# "bash" and the detection under test would never fire.
ln -s "$(command -v bash)" "$BIN/claude"

# What `ccdrive start` launches in place of Claude, given as CCDRIVE_CLAUDE_BIN.
# It writes the arguments it was given to launch-<session id>.args, one per
# line, and then becomes the stand-in under the name claude, so a session that
# start made is one the other verbs can find.
cat > "$BIN/claude-launcher" <<EOF
#!/usr/bin/env bash
sid=""; prev=""
for a in "\$@"; do [[ "\$prev" == --session-id ]] && sid="\$a"; prev="\$a"; done
printf '%s\n' "\$@" > "$ROOT/launch-\$sid.args"
: > "$ROOT/launch-\$sid.log"; printf idle > "$ROOT/launch-\$sid.mode"; : > "$ROOT/launch-\$sid.mode.fault"
exec "$BIN/claude" "$FAKE" "$ROOT/launch-\$sid.log" "$ROOT/launch-\$sid.mode" "$ROOT/launch-\$sid.pid"
EOF
chmod +x "$BIN/claude-launcher"

tm() { "$REAL_TMUX" -S "$SOCK" "$@"; }

# ccdrive under the shim, with a private session registry and settle times short
# enough that the suite runs in seconds. CLAUDE_CONFIG_DIR is what points
# load_session_registry at our fake registry instead of the user's.
#
# The read-back's settles are longer than ccdrive's defaults, not shorter: the
# stand-in repaints on a 0.2 s tick and asks python to draw the composer, so a
# read 0.3 s after the last piece can beat the drawing. The send log goes into
# this run's directory — never the user's.
ccdrive() {
  PATH="$SHIM:$PATH" \
  CLAUDE_CONFIG_DIR="$ROOT/claude" \
  CCDRIVE_DRIVE_SETTLE=0.3 \
  CCDRIVE_DRIVE_SUBMIT_PAUSE=0.2 \
  CCDRIVE_DRIVE_KEY_PAUSE=0.05 \
  CCDRIVE_DRIVE_READBACK_SETTLE=0.5 \
  CCDRIVE_DRIVE_READBACK_RECHECK=0.5 \
  CCDRIVE_DRIVE_CLEAR_SETTLE=0.5 \
  CCDRIVE_SEND_LOG="$ROOT/send.log" \
  CCDRIVE_BUSY_ACTIVITY_S=1 \
    "$CCDRIVE" "$@"
}

# Wait until the stand-in's last repaint has aged past the activity window, so a
# state read reflects the mode it was put in rather than the paint that put it
# there. The real thing does not need this — an idle Claude is quiet for hours —
# but a fixture that changes state by drawing is briefly "recently active" every
# time it does, which is exactly the inference the window exists to make.
#
# 2.6 s against a 1 s window, and the margin is not padding: the comparison is
# in whole seconds, so an age of 1.9 s truncates to 1 and still reads as inside
# it. Window + truncation + the stand-in's 0.2 s paint tick is the real floor.
settle() { sleep 2.6; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); ((VERBOSE)) && printf '  ok   %s\n' "$1"; return 0; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; return 0; }
is()   { [[ "$2" == "$3" ]] && ok "$1" || bad "$1" "want [$3] got [$2]"; }
has()  { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1" "[$2] does not contain [$3]"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1" "[$2] unexpectedly contains [$3]"; }

# --------------------------------------------------------------- fixtures

# Start one fake-Claude session on the private server and register it under a
# session id. Echoes "<uuid>|<logfile>|<modefile>". $3, optional, is the
# composer's faults (test/fake-composer.py), written before the first byte.
start_session() {
  local name="$1" uuid="$2"
  local log="$ROOT/$name.log" mode="$ROOT/$name.mode" pidf="$ROOT/$name.pid"
  : > "$log"; printf 'idle' > "$mode"; printf '%s' "${3-}" > "$mode.fault"
  # `cmd; exec bash` mirrors what ccdrive start does, so the pane's foreground
  # process is a shell and Claude is a DESCENDANT — the case pane_claude_pid
  # exists for. A stand-in run as the pane command directly would skip it.
  # Foreground, and the stand-in reports its own pid: backgrounding it here
  # would hand it /dev/null for stdin and every delivery check would pass while
  # proving nothing.
  tm new-session -d -s "$name" -x 100 -y 40 \
    "'$BIN/claude' '$FAKE' '$log' '$mode' '$pidf'; exec bash -l" >/dev/null
  local i cpid=""
  for ((i = 0; i < 40; i++)); do
    cpid="$(cat "$pidf" 2>/dev/null)"
    [[ -n "$cpid" && "$(cat "/proc/$cpid/comm" 2>/dev/null)" == claude ]] && break
    sleep 0.1
  done
  [[ -n "$cpid" ]] || { echo "fixture: no fake claude for $name" >&2; exit 1; }
  register "$cpid" "$uuid"
  printf '%s|%s|%s' "$uuid" "$log" "$mode"
}

# Write the registry entry Claude itself would write: the live session id keyed
# by pid, procStart-stamped so ccdrive's pid-recycling check passes.
register() {
  local pid="$1" uuid="$2" pstart
  pstart="$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)"
  printf '{"sessionId":"%s","procStart":"%s"}\n' "$uuid" "$pstart" > "$REG/$pid.json"
}

mode() { printf '%s' "$2" > "$1"; }

# Bytes of a log, as hex, for assertions about escape sequences.
loghex() { od -An -tx1 -v "$1" | tr -d ' \n'; }

# How many times one byte appears. Counted per byte rather than by grepping the
# flat hex string, where "0a" also matches the seam between b0 and ad.
bytecount() { od -An -tx1 -v "$1" | tr -s ' ' '\n' | grep -c "^$2\$"; }

# ----------------------------------------------------------------- checks

printf 'ccdrive driving verbs — private server at %s\n' "$SOCK"

U_MAIN="11111111-1111-4111-8111-111111111111"
IFS='|' read -r _ LOG MODE < <(start_session drive-main "$U_MAIN")

# --- send: the whole-message contract -------------------------------------

settle
MSG=$'first line\nsecond line\nthird line'
out="$(ccdrive send --session-id "$U_MAIN" --message "$MSG" --json 2>"$ROOT/err")"; rc=$?
is  "send multi-line exits 0" "$rc" "0"
has "send --json reports the session"  "$out" "\"session_id\": \"$U_MAIN\""
has "send --json reports the pane"     "$out" '"pane": "%'
has "send --json counts lines, not characters" "$out" '"lines": 3'
has "send --json says it sent"         "$out" '"sent": true'
has "send --json carries the pre-state" "$out" '"was_state": "idle"'
hasnt "send --json holds no message text" "$out" "second line"
hasnt "send stderr holds no message text" "$(cat "$ROOT/err")" "second line"

sleep 0.4
raw="$(cat "$LOG")"
hex="$(loghex "$LOG")"
has "the pane received every line"      "$raw" "first line"
has "the pane received the last line"   "$raw" "third line"
# NOT bracketed. ccdrive sends `paste-buffer -r`, not `-p`, because the markers are
# a claim that a human pasted the text and Claude Code answers that claim with
# <pasted_content> tags (see docs/field-notes.md). The stand-in still asks for
# bracketed-paste mode, so a regression to `-p` would put these markers back in
# the log, and these two assertions are what would catch it.
hasnt "the paste was not bracketed (no ESC[200~)" "$hex" "1b5b3230307e"
hasnt "the paste was not bracketed (no ESC[201~)" "$hex" "1b5b3230317e"

# THE WHOLE CONTRACT IS IN THESE THREE BYTES. The message's own newlines arrive
# as LF, which Claude Code's composer inserts; the submit is the one CR in the
# stream, and it is last. `-r` is what keeps them distinct — without it tmux
# rewrites the interior newlines to CR too, all three bytes become 0d, and every
# line submits on its own.
#
# This needs the stand-in's icrnl OFF to be checkable at all, and until
# 2026-09-21 it was not: with the default line discipline the tty rewrote every
# incoming CR to LF, the log showed 0a throughout, and the assertion here read
# "send-keys Enter delivers 0a, not the 0d a reading of 'carriage return' would
# expect". That was the tty talking, not tmux. Enter has always been 0d.
is  "the stream ends with the submit, and it is CR" "${hex: -2}" "0d"
is  "the message's own newlines arrived as LF" \
    "$(bytecount "$LOG" 0a)" "2"
is  "the only CR in the stream is the submit" \
    "$(bytecount "$LOG" 0d)" "1"

# --- send: content is passed through, not interpreted ----------------------

: > "$LOG"
HOSTILE='$(touch /tmp/ccdrive-pwned); `id`; "quoted" '"'"'single'"'"' ; rm -rf / --no-preserve-root'
ccdrive send --session-id "$U_MAIN" --message "$HOSTILE" --json >/dev/null 2>&1
is "hostile message exits 0" "$?" "0"
sleep 0.4
is "hostile message arrived byte-identical" "$(tr -d '\r' < "$LOG" | sed 's/\x1b\[20[01]~//g')" "$HOSTILE"
[[ -e /tmp/ccdrive-pwned ]] && bad "no shell interpreted the message" "/tmp/ccdrive-pwned exists" || ok "no shell interpreted the message"

# --- send: --stdin, the path a program should use ---------------------------

: > "$LOG"
printf 'from stdin\nsecond' | ccdrive send --session-id "$U_MAIN" --stdin --json >/dev/null 2>&1
is "send --stdin exits 0" "$?" "0"
sleep 0.4
has "send --stdin delivered the text" "$(cat "$LOG")" "from stdin"
has "send --stdin kept the second line" "$(cat "$LOG")" "second"

err="$(printf 'x' | ccdrive send --session-id "$U_MAIN" --stdin --message "y" 2>&1)"; rc=$?
is  "--stdin and --message together are refused" "$rc" "2"
has "…and say why" "$err" "pick one"

# --- send: a long message goes in as pieces ------------------------------
#
# Claude Code treats any single input event over 800 characters as a paste and
# wraps it in <pasted_content> tags, markers or no markers, so a long message is
# pasted in pieces of at most 400 characters (see pane_paste_submit). What has
# to hold: it still arrives whole and byte-identical, it went in as more than
# one paste, and no piece stopped inside a word. LC_ALL=C is how a caller under
# systemd runs ccdrive, where bash would count and slice bytes if ccdrive let it; the
# message carries multi-byte characters so a cut through one would show.

: > "$LOG"; : > "$ROOT/pastes"
LONG="$(for i in $(seq 1 60); do printf 'Line %d names @src/routes-%d.go and café™ — ' "$i" "$i"; done)"
LONG+=$'
'"$(printf 'x%.0s' $(seq 1 900))"$'
end'
printf '%s' "$LONG" | LC_ALL=C LANG= ccdrive send --session-id "$U_MAIN" --stdin --json >/dev/null 2>&1
is "a long send exits 0" "$?" "0"
sleep 0.4
is "a long send arrived byte-identical" "$(tr -d '\r' < "$LOG")" "$LONG"
pieces="$(wc -l < "$ROOT/pastes")"
((pieces >= 10)) && ok "a long send went in as pieces ($pieces)" ||
  bad "a long send went in as pieces" "want >= 10 pastes, got $pieces"
# Every piece but the one that had to cut the 900-character run ends just after
# whitespace, so the composer never pauses with a half-typed @path under it.
eval "$(sed -n '/^PASTE_PIECES=()/,/^}/p' "$CCDRIVE")"
DRIVE_PIECE_CHARS=400 paste_pieces "$LONG"
midword=0; long=0
for p in "${PASTE_PIECES[@]:0:${#PASTE_PIECES[@]}-1}"; do
  [[ "$p" =~ [[:space:]]$ ]] || midword=$((midword + 1))
  (($(LC_ALL=C.UTF-8 bash -c 'printf %s "${#1}"' _ "$p") > 400)) && long=$((long + 1))
done
is "only the run with no whitespace was cut mid-word" "$midword" "2"
is "no piece is over 400 characters" "$long" "0"
is "the pieces the suite split match what ccdrive sent" "${#PASTE_PIECES[@]}" "$pieces"

# --- send: control bytes are normalised before anything is pasted ---------
#
# paste-buffer -r delivers every byte as a KEYSTROKE, and the composer does not
# INSERT control bytes, it acts on them: a Tab is completion/navigation, a CR is
# Enter. A tabbed message therefore came back with tabs turned to spaces and a
# stray newline when it went in one piece, and lost most of its text when it was
# pieced (the Tab opened a picker that ate the bytes after it). So `ccdrive send`
# cleans the message first — CR/CRLF to LF, each Tab to four spaces, every other
# C0/C1 control dropped — and the read-back and the paste both use the clean
# form. The unit check first, then end to end.
eval "$(sed -n '/^IFS= read -r -d .. NORMALIZE_PY/,/^PY$/p' "$CCDRIVE")"
eval "$(sed -n '/^NORM_MSG=.*NORM_TABS=0/,/^}/p' "$CCDRIVE")"
# A tab, a CRLF, a lone CR, a C0 control (BEL) and a C1 control (NEL, U+0085).
normalize_message "$(printf 'a\tb\r\nc\x07d\xc2\x85e')"
is  "normalize: tab becomes four spaces, CR/CRLF fold, C0 and C1 drop" \
    "$(printf '%s' "$NORM_MSG" | od -An -c | tr -s ' ')" \
    " a b \\n c d e"
is  "…and the counts are tabs then controls" "$NORM_TABS $NORM_CONTROLS" "1 2"
# A multi-line message whose list markers are followed by tabs, over 400
# characters so it is pieced: it must send in ONE clean attempt, arrive as the
# normalised text, and the send log must record the tabs it removed.
: > "$LOG"; : > "$ROOT/pastes"
TABBED="Please confirm the list below."$'\n\n'
for i in 1 2 3 4; do TABBED+="$i."$'\t'"rate line $i stays flat for both nights, breakfast in"$'\n'; done
TABBED+=$'\n'"Open items:"$'\n'
for w in "release date for the block" "minimum nights on arrival only" "late checkout on departure" "parking for the drivers"; do TABBED+="•"$'\t'"$w"$'\n'; done
TABBED+=$'\n'"Thanks,"$'\n'"Probe"
EXPECT="${TABBED//$'\t'/    }"
printf '%s' "$TABBED" | ccdrive send --session-id "$U_MAIN" --stdin --json >/dev/null 2>&1
is  "a tabbed message sends (exit 0)" "$?" "0"
sleep 0.4
is  "…it arrived as the normalised text, no tab left" "$(tr -d '\r' < "$LOG")" "$EXPECT"
# logf is defined further down, so the send log's last line is read here directly.
tabbedlog() { python3 -c '
import json, sys
r = json.loads(open(sys.argv[1]).read().splitlines()[-1])
print(r["attempts"], r["outcome"], r["cleared"], r["tabs"], r["controls"])' "$ROOT/send.log"; }
is  "…in one attempt, submitted, cleared, counting the 8 tabs it removed" \
    "$(tabbedlog)" "1 submitted True 8 0"

# --- send: refusals -------------------------------------------------------

: > "$LOG"
err="$(ccdrive send --session-id "$U_MAIN" --message "   " 2>&1)"; rc=$?
is  "an empty message is refused" "$rc" "2"
is  "…and nothing was typed" "$(wc -c < "$LOG")" "0"

mode "$MODE" permission
settle
: > "$LOG"
err="$(ccdrive send --session-id "$U_MAIN" --message "2" --json 2>&1)"; rc=$?
is  "send into a dialog is refused" "$rc" "2"
has "…naming the dialog" "$err" "blocked on a dialog"
is  "…and nothing was typed" "$(wc -c < "$LOG")" "0"
mode "$MODE" idle
settle

# --- send: the composer read-back -----------------------------------------
#
# After the last piece ccdrive reads the composer back and presses Enter only on a
# composer that holds the message (see pane_paste_submit's THE READ-BACK). The
# stand-in draws a real composer from the bytes it received, and its fault file
# corrupts what it DRAWS the way real sends have been seen to arrive: a fragment
# moved to the end, a run dropped, a paste placeholder. What must hold: a clean
# composer is submitted once and never cleared; a bad one is cleared with
# Ctrl-E/Ctrl-U/Backspace and never Ctrl-C, read empty, and pasted again in pieces of
# at most 250; a second failure, or a composer that will not empty, is exit 7
# with no Enter at all; and the send log records it without a word of the text.
#
# Each case gets a session of its own, so the fault applies from its first byte.

ev_reset() { : > "$ROOT/events"; }
ev_count() { grep -c -- "$1" "$ROOT/events" 2>/dev/null || true; }
# "<count> <max>" of the pieces staged after the first clear, or before it.
pieces_after_clear()  { awk '/^keys .*C-u/ { c = 1; next } c && /^piece / { n++; if ($2 > m) m = $2 } END { print n + 0, m + 0 }' "$ROOT/events"; }
pieces_before_clear() { awk '/^keys .*C-u/ { exit } /^piece / { n++; if ($2 > m) m = $2 } END { print n + 0, m + 0 }' "$ROOT/events"; }
# The last event: what was pressed or staged last.
ev_last() { tail -1 "$ROOT/events" 2>/dev/null; }
# "<submissions> <equal|differ> <mode>" for a stand-in's log, against $2.
subs() {
  printf '%s' "$2" | python3 -c '
import json, sys
want = sys.stdin.read()
try: s = [json.loads(l) for l in open(sys.argv[1])]
except OSError: s = []
print(len(s), "equal" if s and s[0]["text"] == want else "differ", s[0]["mode"] if s else "-")' "$1.submitted"
}
# A field of the send log's last line: kind, attempts, cleared, outcome, or
# "phases" — every read's phase:verdict in order — or "cropped", any read's.
logf() {
  python3 -c '
import json, sys
r = json.loads(open(sys.argv[1]).read().splitlines()[-1])
f = sys.argv[2]
if f == "phases": print(" ".join(x["phase"] + ":" + x["read"]["verdict"].replace(" ", "-") for x in r["reads"]))
elif f == "cropped": print(any(x["read"].get("cropped") for x in r["reads"] if x["phase"] == "check"))
elif f == "above": print(max([x["read"].get("above", 0) for x in r["reads"] if x["phase"] == "check"] or [0]))
else: print(json.dumps(r[f]))' "$ROOT/send.log" "$1"
}
rb_session() {  # <name> <uuid> <faults> — sets RB_LOG, RB_MODE
  IFS='|' read -r _ RB_LOG RB_MODE < <(start_session "$1" "$2" "$3")
  sleep 0.6   # the first composer drawn
}
rb_done() { tm kill-session -t "=$1" >/dev/null 2>&1; }

# A long message with the characters a terminal changes on the way back: wide
# ones, a combining accent (tmux composes it), a no-break space (kept — it is a
# space, not a control), a tab (turned to spaces before sending), trailing
# spaces, blank lines. Long enough to be cropped in a 40-row pane (15 rows).
RB_LONG="$(for i in $(seq 1 30); do printf 'Row %02d: lantern %d00 of the harbour — café™ 中文 e\xcc\x81 nb\xc2\xa0sp\ttab  \n' "$i" "$i"; [[ $((i % 7)) == 0 ]] && printf '\n'; done)last line, which is the one a displaced fragment lands after"
# What ccdrive sends is the normalised message (the tab is now four spaces), and
# "byte for byte" is byte-identical to that — the read-back and the paste agree.
normalize_message "$RB_LONG"; RB_LONG_N="$NORM_MSG"
U_RB1="61000000-0000-4000-8000-000000000001"
rb_session rb-clean "$U_RB1" ""
ev_reset
out="$(printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RB1" --stdin --json 2>"$ROOT/err")"; rc=$?
is  "read-back: a clean composer is submitted (exit 0)" "$rc" "0"
has "…and --json says it was sent" "$out" '"sent": true'
is  "…exactly once, byte for byte (as the normalised message)" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
is  "…in one attempt" "$(logf attempts)" "1"
is  "…read once, and read whole" "$(logf phases)" "pre:empty check:ok"
is  "…though the composer showed only its last rows" "$(logf cropped)" "True"
is  "…with nothing cleared" "$(ev_count 'C-u')" "0"
is  "…and one Enter" "$(ev_count ' Enter$')" "1"
[[ "$(ev_last)" == *" Enter" ]] && ok "…pressed last" || bad "…pressed last" "$(ev_last)"
hasnt "…and nothing on stderr" "$(cat "$ROOT/err")" "ccdrive:"
rb_done rb-clean

# A fragment from the middle moved to the end, on the first paste only: the
# displaced-fragment defect. The tail no longer matches, so the composer is
# cleared — Ctrl-E/Ctrl-U/Backspace, never Ctrl-C — read empty, and the retry's pieces
# are at most 250 characters.
RB_MID="$(for i in $(seq 1 9); do printf 'Item %d: seven bright lanterns hang above the quiet harbour street, number %d00\n' "$i" "$i"; done)And that is the end of the list."
U_RB2="61000000-0000-4000-8000-000000000002"
rb_session rb-displace "$U_RB2" "displace-once"
ev_reset
out="$(printf '%s' "$RB_MID" | ccdrive send --session-id "$U_RB2" --stdin --json 2>"$ROOT/err")"; rc=$?
is  "displaced fragment: the retry is submitted (exit 0)" "$rc" "0"
is  "…the message, once, intact" "$(subs "$RB_LOG" "$RB_MID")" "1 equal prompt"
is  "…found by the tail check, twice, then cleared and read empty" "$(logf phases)" \
    "pre:empty check:mismatch-tail recheck:mismatch-tail clear:empty check:ok"
is  "…recorded as kind tail, two attempts, cleared" "$(logf kind) $(logf attempts) $(logf cleared)" '"tail" 2 true'
read -r n1 m1 < <(pieces_before_clear)
((n1 >= 2 && m1 <= 400 && m1 > 250)) && ok "…the first paste in pieces of at most 400 ($n1, max $m1)" ||
  bad "…the first paste in pieces of at most 400" "got $n1 pieces, max $m1"
read -r n2 m2 < <(pieces_after_clear)
((n2 > n1 && m2 <= 250)) && ok "…the retry in more pieces, none over 250 ($n2, max $m2)" ||
  bad "…the retry in more pieces, none over 250" "got $n2 pieces, max $m2, after $n1"
is  "…no Ctrl-C reached the pane, at any point" "$(ev_count 'C-c')/$(bytecount "$RB_LOG" 03)" "0/0"
is  "…one Enter, after the retry" "$(ev_count ' Enter$')" "1"
[[ "$(ev_last)" == *" Enter" ]] && ok "…and it was the last thing pressed" || bad "…and it was the last thing pressed" "$(ev_last)"
has "…and a human is told it took a retry" "$(cat "$ROOT/err")" "the retry did"
rb_done rb-displace

# The cursor left short of the end after the paste, as the real one was after
# text with zero-width characters: Ctrl-U and Backspace delete behind the cursor
# only, so a clear without Ctrl-E would leave the last characters behind, never
# read empty, and refuse a send that a retry would have delivered.
U_RB11="61000000-0000-4000-8000-00000000000b"
rb_session rb-cursor "$U_RB11" "displace-once cursor-short"
ev_reset
printf '%s' "$RB_MID" | ccdrive send --session-id "$U_RB11" --stdin --json >/dev/null 2>&1; rc=$?
is  "cursor short of the end: the composer still clears, and the retry is submitted" "$rc" "0"
is  "…the message, once, intact" "$(subs "$RB_LOG" "$RB_MID")" "1 equal prompt"
has "…emptied in one round" "$(logf phases)" "clear:empty check:ok"
rb_done rb-cursor

# A paste placeholder in the middle with the tail intact: the collapsed paste.
# Only the placeholder check can see it.
RB_SHORT="$(for i in 1 2 3 4 5; do printf 'Line %d of a short message that fits in the composer whole.\n' "$i"; done)And the last line."
U_RB3="61000000-0000-4000-8000-000000000003"
rb_session rb-pasted "$U_RB3" "pasted-once"
ev_reset
ccdrive send --session-id "$U_RB3" --message "$RB_SHORT" --json >/dev/null 2>&1; rc=$?
is  "collapsed paste: the retry is submitted (exit 0)" "$rc" "0"
is  "…the message, once, intact" "$(subs "$RB_LOG" "$RB_SHORT")" "1 equal prompt"
is  "…found by the placeholder check" "$(logf kind)" '"pasted"'
rb_done rb-pasted

# A run dropped from the middle, the end untouched: the tail check passes, and
# only the whole-text comparison — possible because the composer fits — sees it.
U_RB4="61000000-0000-4000-8000-000000000004"
rb_session rb-drop "$U_RB4" "drop-once"
ev_reset
ccdrive send --session-id "$U_RB4" --message "$RB_SHORT" --json >/dev/null 2>&1; rc=$?
is  "dropped run: the retry is submitted (exit 0)" "$rc" "0"
is  "…the message, once, intact" "$(subs "$RB_LOG" "$RB_SHORT")" "1 equal prompt"
is  "…found by the whole-text check" "$(logf kind)" '"text"'
rb_done rb-drop

# Wrong twice: refused with exit 7 and nothing submitted. Enter is never
# pressed on a composer that failed the check, and the composer is left empty.
U_RB5="61000000-0000-4000-8000-000000000005"
rb_session rb-twice "$U_RB5" "displace-always"
ev_reset
out="$(printf '%s' "$RB_MID" | ccdrive send --session-id "$U_RB5" --stdin --json 2>"$ROOT/err")"; rc=$?
is  "wrong twice: exit 7" "$rc" "7"
pj() { printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(json.dumps(d[k]) for k in sys.argv[1:]))' "$@"; }
is  "…--json names the error and the kind" "$(pj error kind)" '"send_garbled" "tail"'
is  "…after two attempts, cleared, not sent" "$(pj attempts cleared sent)" "2 true false"
has "…and says so on stderr" "$(cat "$ROOT/err")" "send_garbled (tail)"
has "…saying it is safe to send again" "$(cat "$ROOT/err")" "Sending it again is safe"
is  "…nothing was submitted" "$(subs "$RB_LOG" "$RB_MID")" "0 differ -"
is  "…no Enter was pressed" "$(ev_count ' Enter$')/$(bytecount "$RB_LOG" 0d)" "0/0"
is  "…and no Ctrl-C either" "$(ev_count 'C-c')/$(bytecount "$RB_LOG" 03)" "0/0"
[[ "$(logf phases)" == *"clear:empty" ]] && ok "…and the composer was read empty last" ||
  bad "…and the composer was read empty last" "$(logf phases)"
hasnt "…--json holds no message text" "$out" "lanterns"
rb_done rb-twice

# A composer that will not empty: refused with cleared false, and nothing more
# is typed into it — no retry, no Enter, and no Ctrl-C to make it empty.
U_RB6="61000000-0000-4000-8000-000000000006"
rb_session rb-noclear "$U_RB6" "displace-once noclear"
ev_reset
out="$(printf '%s' "$RB_MID" | CCDRIVE_DRIVE_CLEAR_ROUNDS=2 ccdrive send --session-id "$U_RB6" --stdin --json 2>"$ROOT/err")"; rc=$?
is  "will not clear: exit 7" "$rc" "7"
is  "…after one attempt, not cleared" "$(pj attempts cleared sent)" "1 false false"
has "…and says the composer may still hold it" "$(cat "$ROOT/err")" "may still hold"
is  "…two clearing rounds, each read, neither empty" "$(logf phases)" \
    "pre:empty check:mismatch-tail recheck:mismatch-tail clear:text clear:text"
is  "…no retry was pasted" "$(pieces_after_clear)" "0 0"
is  "…no Enter" "$(ev_count ' Enter$')/$(bytecount "$RB_LOG" 0d)" "0/0"
is  "…and no Ctrl-C" "$(ev_count 'C-c')/$(bytecount "$RB_LOG" 03)" "0/0"
rb_done rb-noclear

# A composer left in shell mode. Enter would run the sentence as a shell command
# in a session that does not ask permission, so it is a mismatch; the clear's
# Backspace on the emptied composer leaves shell mode, and the retry goes in as
# a prompt.
U_RB7="61000000-0000-4000-8000-000000000007"
rb_session rb-shell "$U_RB7" "shell"
ev_reset
ccdrive send --session-id "$U_RB7" --message "run the tests and tell me what failed" --json >/dev/null 2>&1; rc=$?
is  "shell mode: the retry is submitted (exit 0)" "$rc" "0"
is  "…as a prompt, never as a command" "$(subs "$RB_LOG" "run the tests and tell me what failed")" "1 equal prompt"
is  "…found by the marker" "$(logf kind)" '"mode"'
rb_done rb-shell

# …and a message that starts with ! is a shell command on purpose: the marker
# is ! and the text after it is the message after its !, which is not a mismatch.
U_RB8="61000000-0000-4000-8000-000000000008"
rb_session rb-bang "$U_RB8" ""
ev_reset
ccdrive send --session-id "$U_RB8" --message "!git status --short" --json >/dev/null 2>&1; rc=$?
is  "a message starting with ! is sent (exit 0)" "$rc" "0"
is  "…in shell mode, first time" "$(subs "$RB_LOG" "git status --short") $(logf attempts)" "1 equal shell 1"
rb_done rb-bang

# A carriage return in the message goes in as a line break: as a CR it would be
# Enter, submit half the message mid-paste, and a retry would send that half twice.
U_RB9="61000000-0000-4000-8000-000000000009"
rb_session rb-cr "$U_RB9" ""
ev_reset
ccdrive send --session-id "$U_RB9" --message $'one\r\ntwo\rthree' --json >/dev/null 2>&1; rc=$?
is  "a CR in the message: sent (exit 0)" "$rc" "0"
is  "…as one message with line breaks" "$(subs "$RB_LOG" $'one\ntwo\nthree')" "1 equal prompt"
is  "…and the only CR in the stream is the submit" "$(bytecount "$RB_LOG" 0d)" "1"
rb_done rb-cr

# --- the 2.1.326 composer: scrolled rows are counted on the rule ----------
#
# From 2.1.326 a composer too long to show whole says so on its top rule
# ("─── ↑ 9 more ───") and draws no ❯ at all in prompt mode, so the reader that
# wanted a ❯ under a rule found no composer after every long paste and refused
# it as no_composer, with the message left unsubmitted in the composer
# (2026-11-17, a 809-character message at 80x24).
U_RC1="61000000-0000-4000-8000-000000000021"
rb_session rc-clean "$U_RC1" "chrome-326"
ev_reset
printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RC1" --stdin --json >/dev/null 2>"$ROOT/err"; rc=$?
is  "2.1.326 chrome: a scrolled composer is submitted (exit 0)" "$rc" "0"
is  "…exactly once, byte for byte" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
is  "…read once, and read whole" "$(logf phases)" "pre:empty check:ok"
(( $(logf above) > 0 )) && ok "…with the rows scrolled above it counted off the rule ($(logf above))" ||
  bad "…with the rows scrolled above it counted off the rule" "$(logf above)"
rb_done rc-clean

# The read-back still has teeth on the newer chrome: a displaced fragment in a
# scrolled composer is a tail mismatch, cleared, and the retry goes in.
U_RC2="61000000-0000-4000-8000-000000000022"
rb_session rc-displace "$U_RC2" "chrome-326 displace-once"
ev_reset
printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RC2" --stdin --json >/dev/null 2>&1; rc=$?
is  "2.1.326 chrome, displaced fragment: the retry is submitted (exit 0)" "$rc" "0"
is  "…the message, once, intact" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
is  "…found by the tail check, cleared, read empty" "$(logf phases)" \
    "pre:empty check:mismatch-tail recheck:mismatch-tail clear:empty check:ok"
rb_done rc-displace

# Shell mode keeps its ! on the first visible row when scrolled, so a long
# sentence pasted into it is still caught by the marker.
U_RC3="61000000-0000-4000-8000-000000000023"
rb_session rc-shell "$U_RC3" "chrome-326 shell"
ev_reset
printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RC3" --stdin --json >/dev/null 2>&1; rc=$?
is  "2.1.326 chrome, shell mode: the retry is submitted (exit 0)" "$rc" "0"
is  "…as a prompt, never as a command" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
is  "…found by the marker" "$(logf kind)" '"mode"'
rb_done rc-shell

# A scroll that stops on a blank line of the message makes the first visible row
# blank: nothing on it at all once tmux trims the indent. The reader wanted that
# row indented and found no composer, so a three-paragraph message was refused as
# no_composer at one width and sent at another (2026-11-18, 80x24).
# Ten lines, a blank one, fourteen more: in a 15-row composer the blank line is
# exactly the first row shown. (The substitution drops only the final newline, so
# the count is 25 rows; a trailing literal glued onto it would make it 24 and put
# line 10 on top instead, which reads fine and proves nothing.)
RB_GAP="$(for i in $(seq 1 10); do printf 'First paragraph, line %02d, before the gap.\n' "$i"; done; printf '\n'; for i in $(seq 1 14); do printf 'Second paragraph, line %02d, after the gap.\n' "$i"; done)"
U_RC4="61000000-0000-4000-8000-000000000024"
rb_session rc-gap "$U_RC4" "chrome-326"
ev_reset
printf '%s' "$RB_GAP" | ccdrive send --session-id "$U_RC4" --stdin --json >/dev/null 2>&1; rc=$?
is  "2.1.326 chrome, a blank first visible row: submitted (exit 0)" "$rc" "0"
is  "…exactly once, byte for byte" "$(subs "$RB_LOG" "$RB_GAP")" "1 equal prompt"
is  "…read once, and read whole" "$(logf phases)" "pre:empty check:ok"
is  "…with the rows above it counted off the rule" "$(logf above)" "10"
rb_done rc-gap

# The same screen left behind by a refused send is a composer holding text, so
# the next send empties it first rather than refusing it as no_composer before
# anything is typed.
U_RC5="61000000-0000-4000-8000-000000000025"
rb_session rc-gap-again "$U_RC5" "chrome-326"
printf '%s' "$RB_GAP" | tm load-buffer -b rc-gap-again - && tm paste-buffer -t rc-gap-again -b rc-gap-again -d -r; sleep 0.6
ev_reset
printf '%s' "$RB_GAP" | ccdrive send --session-id "$U_RC5" --stdin --json >/dev/null 2>&1; rc=$?
is  "…its leftover, sent again: submitted (exit 0)" "$rc" "0"
is  "…once, not twice over" "$(subs "$RB_LOG" "$RB_GAP")" "1 equal prompt"
is  "…emptied before the paste" "$(logf phases)" "pre:text clear:empty check:ok"
rb_done rc-gap-again

# --- text already in the composer is emptied before anything is pasted ----

# A few words someone left there: cleared, read empty, then the message alone.
U_RO1="61000000-0000-4000-8000-000000000031"
rb_session ro-draft "$U_RO1" ""
tm send-keys -t ro-draft -l "half a thought nobody sent" >/dev/null; sleep 0.6
ev_reset
ccdrive send --session-id "$U_RO1" --message "$RB_SHORT" --json >/dev/null 2>&1; rc=$?
is  "text left in the composer: the send is submitted (exit 0)" "$rc" "0"
is  "…as the message alone" "$(subs "$RB_LOG" "$RB_SHORT")" "1 equal prompt"
is  "…emptied before the paste, then read back once" "$(logf phases)" "pre:text clear:empty check:ok"
is  "…in one attempt" "$(logf attempts)" "1"
rb_done ro-draft

# The case that made it a rule: a refused send leaves the whole message in a
# composer too long to show whole, and the caller sends it again. Pasted after
# it, only the ending was visible and it was the message's own, so the read-back
# passed and Enter would have submitted the message twice over.
U_RO2="61000000-0000-4000-8000-000000000032"
rb_session ro-again "$U_RO2" "chrome-326"
printf '%s' "$RB_LONG_N" | tm load-buffer -b ro-again - && tm paste-buffer -t ro-again -b ro-again -d -r; sleep 0.6
ev_reset
printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RO2" --stdin --json >/dev/null 2>&1; rc=$?
is  "a refused send's leftover, sent again: submitted (exit 0)" "$rc" "0"
is  "…once, not twice over" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
is  "…emptied before the paste" "$(logf phases)" "pre:text clear:empty check:ok"
rb_done ro-again

# The same on the older chrome, where the reader always found the composer: the
# doubling is the paste-after-old-text's own, not the 2.1.326 reader's.
U_RO4="61000000-0000-4000-8000-000000000034"
rb_session ro-again-old "$U_RO4" ""
printf '%s' "$RB_LONG_N" | tm load-buffer -b ro-again-old - && tm paste-buffer -t ro-again-old -b ro-again-old -d -r; sleep 0.6
ev_reset
printf '%s' "$RB_LONG" | ccdrive send --session-id "$U_RO4" --stdin --json >/dev/null 2>&1; rc=$?
is  "…and on the older chrome: submitted (exit 0)" "$rc" "0"
is  "…once, not twice over" "$(subs "$RB_LOG" "$RB_LONG_N")" "1 equal prompt"
rb_done ro-again-old

# Text that will not empty: refused before the message is typed, nothing pasted,
# nothing submitted.
U_RO3="61000000-0000-4000-8000-000000000033"
rb_session ro-stuck "$U_RO3" "noclear"
tm send-keys -t ro-stuck -l "half a thought nobody sent" >/dev/null; sleep 0.6
ev_reset
err="$(CCDRIVE_DRIVE_CLEAR_ROUNDS=2 ccdrive send --session-id "$U_RO3" --message "$RB_SHORT" 2>&1)"; rc=$?
is  "text that will not empty: refused (exit 2)" "$rc" "2"
has "…saying the composer already held text" "$err" "already had text in its composer"
is  "…the message was never pasted" "$(ev_count '^piece')" "0"
is  "…and nothing was submitted" "$(subs "$RB_LOG" "$RB_SHORT") $(ev_count ' Enter$')/$(bytecount "$RB_LOG" 0d)" "0 differ - 0/0"
is  "…logged as kind occupied, not cleared, before typing" "$(logf kind) $(logf cleared) $(logf outcome)" \
    '"occupied" false "refused_before_typing"'
rb_done ro-stuck

# No composer on screen before anything is typed: refused (exit 2), nothing typed.
U_RB10="61000000-0000-4000-8000-00000000000a"
rb_session rb-blank "$U_RB10" ""
mode "$RB_MODE" blank
sleep 0.6
ev_reset
err="$(ccdrive send --session-id "$U_RB10" --message "hello" 2>&1)"; rc=$?
is  "no composer on screen: refused (exit 2)" "$rc" "2"
has "…saying nothing was typed" "$err" "nothing was typed"
is  "…and nothing was" "$(wc -c < "$RB_LOG"):$(ev_count '^piece')" "0:0"
is  "…logged as refused before typing" "$(logf outcome)" '"refused_before_typing"'
rb_done rb-blank

# The send log: one JSON line per send, and no text from any message in it.
log_ok="$(python3 -c '
import json, sys
n = 0
for line in open(sys.argv[1]):
    json.loads(line); n += 1
print(n)' "$ROOT/send.log" 2>&1)"
[[ "$log_ok" =~ ^[0-9]+$ ]] && ((log_ok >= 10)) && ok "the send log is one JSON line per send ($log_ok)" ||
  bad "the send log is one JSON line per send" "$log_ok"
for word in lanterns café "the tests" "git status" "short message" ccdrive-pwned "first line"; do
  hasnt "the send log holds no message text ($word)" "$(cat "$ROOT/send.log")" "$word"
done

# --- send and interrupt: no pane, and no session --------------------------

# A ghost: a live process carrying a session id, with no tmux pane anywhere.
sleep 300 & GHOST_PID=$!
U_GHOST="22222222-2222-4222-8222-222222222222"
register "$GHOST_PID" "$U_GHOST"

err="$(ccdrive send --session-id "$U_GHOST" --message hi 2>&1)"; rc=$?
is  "send to a ghost is exit 5, not 4" "$rc" "5"
has "…and says there is nowhere to type" "$err" "no tmux pane"
err="$(ccdrive interrupt --session-id "$U_GHOST" 2>&1)"; rc=$?
is  "interrupt on a ghost is exit 5" "$rc" "5"

U_NONE="33333333-3333-4333-8333-333333333333"
err="$(ccdrive send --session-id "$U_NONE" --message hi 2>&1)"; rc=$?
is  "send to an unknown id is exit 4" "$rc" "4"
has "…and says no such session" "$err" "no live session"
err="$(ccdrive interrupt --session-id "$U_NONE" 2>&1)"; rc=$?
is  "interrupt on an unknown id is exit 4" "$rc" "4"

# A ccdrive-started session whose Claude has exited: still a session, still carries
# @cc_session_id, and nowhere to type. The id resolves through the option
# fallback — which is exactly the case the option is still correct for — and the
# refusal has to come from the pane scan rather than from resolution.
U_BARE="44444444-4444-4444-8444-444444444444"
tm new-session -d -s drive-bare -x 100 -y 40 "exec bash -l" >/dev/null
tm set-option -t drive-bare @cc_session_id "$U_BARE" >/dev/null
sleep 0.5
err="$(ccdrive send --session-id "$U_BARE" --message hi 2>&1)"; rc=$?
is  "send into a session with no Claude is exit 5" "$rc" "5"
has "…and says the pane is a bare shell" "$err" "bare shell"

# The same id on TWO tmux sessions: the shell a Claude exited from, and the
# session that resumed it under "<name>-2". tmux lists the older one first, and
# that order is the bug (2026-10-01) — first match
# resolved to the shell, so the shell is made first here on purpose.
U_DUP="55555555-5555-4555-8555-555555555555"
tm new-session -d -s drive-dup -x 100 -y 40 "exec bash -l" >/dev/null
tm set-option -t drive-dup @cc_session_id "$U_DUP" >/dev/null
IFS='|' read -r _ DUP_LOG _ < <(start_session drive-dup-2 "$U_DUP")
tm set-option -t drive-dup-2 @cc_session_id "$U_DUP" >/dev/null
is  "fixture: the shell is listed before the live session" \
    "$(tm list-sessions -F '#{session_name}' | grep -m1 '^drive-dup')" "drive-dup"
settle
out="$(ccdrive dialog --session-id "$U_DUP" --json 2>&1)"; rc=$?
is  "dialog on an id a shell also carries exits 0" "$rc" "0"
has "…and reads the live session, not the shell" "$out" '"name": "drive-dup-2"'
ccdrive send --session-id "$U_DUP" --message "to the resumed one" --json >/dev/null 2>&1; rc=$?
is  "send to that id exits 0" "$rc" "0"
sleep 0.4
has "…and lands in the live session's pane" "$(cat "$DUP_LOG")" "to the resumed one"
# Stop resolves the same way, and the name guard is what shows it without
# stopping anything: confirming the SHELL's name is now a mismatch. Before the
# fix it matched, and the stop killed the shell and reported success.
err="$(ccdrive stop --session-id "$U_DUP" --confirm-name drive-dup 2>&1)"; rc=$?
is  "stop by that id confirming the shell's name is refused (exit 3)" "$rc" "3"
has "…because the id is the live session's" "$err" "named 'drive-dup-2'"
tm kill-session -t =drive-dup-2 >/dev/null 2>&1
tm kill-session -t =drive-dup >/dev/null 2>&1

# --- interrupt ------------------------------------------------------------

: > "$LOG"
mode "$MODE" busy
settle
out="$(ccdrive interrupt --session-id "$U_MAIN" --json 2>"$ROOT/err")"; rc=$?
is  "interrupt of a busy session exits 0" "$rc" "0"
has "…reports it was busy"      "$out" '"was_state": "busy"'
has "…reports it is no longer"  "$out" '"state": "idle"'
has "…and claims the interrupt" "$out" '"interrupted": true'
is  "a lone Escape (0x1b) reached the pane" "$(loghex "$LOG")" "1b"

: > "$LOG"
settle
out="$(ccdrive interrupt --session-id "$U_MAIN" --json 2>/dev/null)"; rc=$?
is  "interrupt of an idle session exits 0" "$rc" "0"
has "…and does not claim an interrupt that did not happen" "$out" '"interrupted": false'

# --- the human forms ------------------------------------------------------

: > "$LOG"
out="$(ccdrive send drive-main "hello by name" 2>&1)"; rc=$?
is  "the human form resolves a session by name" "$rc" "0"
has "…and says what it did" "$out" "sent 1 line(s) to drive-main"
sleep 0.4
has "…and the text arrived" "$(cat "$LOG")" "hello by name"

# The stand-in redraws its composer when the send is submitted, as the real one
# does, and that repaint is activity: without the settle the session reads busy
# and the interrupt reports one it did not cause.
settle
out="$(ccdrive interrupt drive-main 2>&1)"; rc=$?
is  "interrupt by name exits 0" "$rc" "0"
has "…and reports the gesture" "$out" "sent Escape to drive-main"

# --- dialog and answer -----------------------------------------------------
#
# test/dialogs.sh proves the parser against real captured screens; what is left
# for a live server is the round trip — that `answer` verifies before it injects,
# that its refusals send nothing, and that `dialog` reports absence as an
# ordinary answer rather than as an error.

mode "$MODE" idle
settle
out="$(ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null)"; rc=$?
is  "dialog with nothing on screen exits 0" "$rc" "0"
has "…and says so in the payload"      "$out" '"present": false'
has "…with an empty option list"       "$out" '"options": []'

mode "$MODE" permission
settle
out="$(ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null)"
has "dialog finds the dialog"          "$out" '"present": true'
has "…and reports its kind"            "$out" '"kind": "permission"'
has "…and the option the cursor is on" "$out" '"selected": "1"'
has "…and the third option, verbatim"  "$out" 'No, and tell Claude what to do differently (esc)'
# A label containing a comma survives as ONE option. It cannot be otherwise:
# "Yes, and do not ask again" through a comma-separated array is two options,
# and the caller renders a choice nobody was offered.
is  "…and a comma in a label does not split it" \
    "$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["options"]))')" "3"
FP="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["fingerprint"])')"
[[ -n "$FP" && "$FP" != None ]] && ok "…and a fingerprint" || bad "…and a fingerprint" "got [$FP]"

# The verify half of verify-inject-confirm. Each refusal must leave the pane
# untouched — that is the difference between refusing and half-answering.
: > "$LOG"
err="$(ccdrive answer --session-id "$U_MAIN" --option 1 --expect deadbeefdeadbeef 2>&1)"; rc=$?
is  "answering with a stale fingerprint is exit 6" "$rc" "6"
has "…naming both fingerprints"        "$err" "deadbeefdeadbeef"
is  "…and nothing was typed"           "$(wc -c < "$LOG")" "0"

err="$(ccdrive answer --session-id "$U_MAIN" --option 9 2>&1)"; rc=$?
is  "an option the dialog lacks is a refusal, not a race" "$rc" "2"
has "…listing what it does offer"      "$err" "it offers: 1 2 3"
is  "…and nothing was typed"           "$(wc -c < "$LOG")" "0"

err="$(ccdrive answer --session-id "$U_MAIN" 2>&1)"; rc=$?
is  "answering with no option at all is refused" "$rc" "2"
is  "…and nothing was typed"           "$(wc -c < "$LOG")" "0"

# The inject half, with the right fingerprint. This stand-in ignores every key,
# which is the dialog that does not respond: the digit goes in, and nothing
# else does. An Enter here would confirm option 1, which nobody asked for.
: > "$LOG"
out="$(ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$FP" --json 2>/dev/null)"; rc=$?
is  "answering with the right fingerprint exits 0" "$rc" "0"
has "…echoing the option it sent"      "$out" '"option": "2"'
has "…and the fingerprint it answered" "$out" "\"answered_fingerprint\": \"$FP\""
has "…the key reached the pane"        "$(cat "$LOG")" "2"
is  "…and no Enter followed it"        "$(bytecount "$LOG" 0d)" "0"
has "…so it does not claim the dialog resolved" "$out" '"resolved": false'

# --- a digit is the whole answer (Claude Code 2.1.310) --------------------
#
# Measured 2026-10-26: every numbered dialog acts on the digit with no Enter.
# Until then `answer` pressed Enter after the digit anyway, and after a question
# tab of a multi-question AskUserQuestion that Enter answered the NEXT question
# with its first option. The "auq" stand-in records every answer it was given,
# so an Enter nobody chose shows up as an answer nobody gave.

dialog_fp() {
  ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["fingerprint"])'
}

: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" permission-live
settle
out="$(ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$(dialog_fp)" --json 2>/dev/null)"; rc=$?
is  "a dialog that acts on the digit is answered (exit 0)" "$rc" "0"
has "…and resolved"                    "$out" '"resolved": true'
is  "…with the option asked for"       "$(cat "$MODE.chosen" 2>/dev/null)" "Yes, and do not ask again"
is  "…and no Enter at all"             "$(bytecount "$LOG" 0d)" "0"

# The human forms: dialog and answer take a session name, as send and interrupt
# do, through the same resolver, and the fingerprint dialog prints is the one
# --json reports.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" permission-live
settle
out="$(ccdrive dialog drive-main 2>&1)"; rc=$?
is  "dialog by name exits 0"           "$rc" "0"
has "…and shows the options"           "$out" "2. Yes, and do not ask again"
FPN="$(sed -n 's/^  fingerprint //p' <<<"$out")"
is  "…with the fingerprint --json reports" "$FPN" "$(dialog_fp)"
out="$(ccdrive answer drive-main --option 2 --expect "$FPN" 2>&1)"; rc=$?
is  "answer by name exits 0"           "$rc" "0"
has "…and says it answered"            "$out" "answered 2 on drive-main"
is  "…with the option asked for"       "$(cat "$MODE.chosen" 2>/dev/null)" "Yes, and do not ask again"
settle

# The one Enter left: a dialog whose digit only moves the cursor. It is pressed
# after a look shows the cursor arrived on the option and was not there before.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" permission-cursor
settle
out="$(ccdrive answer --session-id "$U_MAIN" --option 3 --expect "$(dialog_fp)" --json 2>/dev/null)"; rc=$?
is  "a dialog whose digit moves the cursor is answered (exit 0)" "$rc" "0"
has "…and resolved"                    "$out" '"resolved": true'
is  "…with the option asked for"       "$(cat "$MODE.chosen" 2>/dev/null)" "No, and tell Claude what to do differently (esc)"
is  "…by exactly one Enter"            "$(bytecount "$LOG" 0d)" "1"

# Asking for the option the cursor is already on gives no evidence that the
# digit did anything, so there is no Enter. That is the price of never
# answering a successor: a dialog identical to one just answered by its digit
# looks exactly like this.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" permission-cursor
settle
out="$(ccdrive answer --session-id "$U_MAIN" --option 1 --expect "$(dialog_fp)" --json 2>/dev/null)"; rc=$?
is  "…the option already highlighted gets no Enter" "$(bytecount "$LOG" 0d)" "0"
has "…and is not claimed as resolved" "$out" '"resolved": false'
mode "$MODE" idle
settle

# Two questions, then the review step, one answer each, as a caller sends
# them.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" auq
settle
out="$(ccdrive answer --session-id "$U_MAIN" --option 3 --expect "$(dialog_fp)" --json 2>/dev/null)"; rc=$?
is  "the first question is answered (exit 0)" "$rc" "0"
has "…and another dialog followed"     "$out" '"dialog_now": "'
out="$(ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null)"
has "…which is the second question, unanswered" "$out" "How large should the banner be?"
ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$(dialog_fp)" --json >/dev/null 2>&1; rc=$?
is  "the second question is answered (exit 0)" "$rc" "0"
settle
out="$(ccdrive list --json 2>/dev/null)"
has "the review step, which draws no footer, reads as permission" "$out" '"state": "permission"'
out="$(ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null)"
has "…and dialog reads it"             "$out" '"present": true'
has "…offering Submit"                 "$out" '"label": "Submit answers"'
has "…and Cancel"                      "$out" '"label": "Cancel"'
# --json escapes everything outside ASCII, so the arrow is \u2192 here.
has "…with both answers in its question" "$out" 'banner use? \u2192 Blue'
has "…both"                            "$out" 'banner be? \u2192 Large'
err="$(ccdrive send --session-id "$U_MAIN" --message "hello" 2>&1)"; rc=$?
is  "…and a send into it is refused"   "$rc" "2"
out="$(ccdrive answer --session-id "$U_MAIN" --option 1 --expect "$(dialog_fp)" --json 2>/dev/null)"; rc=$?
is  "Submit is answered (exit 0)"      "$rc" "0"
has "…and nothing is left on screen"   "$out" '"dialog_now": null'
is  "every answer is the one asked for, and they were submitted" "$(cat "$MODE.chosen" 2>/dev/null)" "Blue Large submitted"
is  "…with no Enter anywhere"          "$(bytecount "$LOG" 0d)" "0"
mode "$MODE" idle
settle

# dialog_gone the other way: no dialog on screen at all.
mode "$MODE" idle
settle
: > "$LOG"
err="$(ccdrive answer --session-id "$U_MAIN" --option 1 2>&1)"; rc=$?
is  "answering when no dialog is up is exit 6" "$rc" "6"
has "…and says nothing was sent"       "$err" "nothing was sent"
is  "…and nothing was typed"           "$(wc -c < "$LOG")" "0"

# --- a menu with no numbers: the folder-trust screen -----------------------
#
# dialogs.sh parses the real screens. What needs a live pane is that the menu is
# SEEN — the stand-in draws it from the top of a 40-row pane, as Claude Code
# does, so the bottom 30 rows are blank and a window counted from the bottom of
# the pane holds nothing — and that answering it moves the cursor, looks, and
# only then presses Enter. The Enter is the dangerous byte: this screen
# highlights "No, exit" by default, and a stray Enter ends the session.
#
# The log is emptied BEFORE the mode is set: the stand-in counts the arrows that
# arrive after it enters the mode, by offset into the log.

arrows() { od -An -tx1 -v "$LOG" | tr -s ' \n' ' ' | grep -oE "1b (5b|4f) $1" | wc -l; }
trust_fp() {
  ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["fingerprint"])'
}

: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" trust
settle
out="$(ccdrive list --json 2>/dev/null)"
has "a trust screen at the top of a tall pane reads as permission" "$out" '"state": "permission"'
err="$(ccdrive send --session-id "$U_MAIN" --message "run the tests" 2>&1)"; rc=$?
is  "send into the trust screen is refused" "$rc" "2"
has "…as a dialog" "$err" "blocked on a dialog"
is  "…and nothing was typed" "$(wc -c < "$LOG")" "0"

out="$(ccdrive dialog --session-id "$U_MAIN" --json 2>/dev/null)"
has "dialog reads the menu"               "$out" '"present": true'
has "…its first option, as presented"     "$out" '"label": "No, exit"'
has "…its second"                         "$out" '"label": "Yes, I trust this folder"'
has "…the cursor where the screen has it" "$out" '"selected": "1"'
has "…and the folder in the question"     "$out" '/home/you/prj/zz-trust'
TFP="$(trust_fp)"

err="$(ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$TFP" --text yes 2>&1)"; rc=$?
is  "free text into a menu is refused" "$rc" "2"
is  "…and nothing was typed" "$(wc -c < "$LOG")" "0"

out="$(ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$TFP" --json 2>/dev/null)"; rc=$?
is  "answering the menu exits 0" "$rc" "0"
has "…and reports it resolved" "$out" '"resolved": true'
is  "…the option confirmed is the one asked for" "$(cat "$MODE.chosen" 2>/dev/null)" "Yes, I trust this folder"
is  "…reached by exactly one Down" "$(arrows 42)" "1"
is  "…and no Up" "$(arrows 41)" "0"
is  "…with no digit typed" "$(bytecount "$LOG" 32)" "0"
is  "…and exactly one Enter" "$(bytecount "$LOG" 0d)" "1"

# Already on the option: no arrows, one look, one Enter.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" trust
settle
ccdrive answer --session-id "$U_MAIN" --option 1 --expect "$(trust_fp)" >/dev/null 2>&1; rc=$?
is  "answering the highlighted option exits 0" "$rc" "0"
is  "…confirms it" "$(cat "$MODE.chosen" 2>/dev/null)" "No, exit"
is  "…with no arrows" "$(( $(arrows 42) + $(arrows 41) ))" "0"
is  "…and one Enter" "$(bytecount "$LOG" 0d)" "1"

# A cursor that does not arrive gets no Enter. Enter confirms whatever is
# highlighted, so pressing it anyway would answer a question nobody chose.
: > "$LOG"; rm -f "$MODE.chosen"
mode "$MODE" trust-frozen
settle
err="$(ccdrive answer --session-id "$U_MAIN" --option 2 --expect "$(trust_fp)" 2>&1)"; rc=$?
is  "a cursor that will not move is exit 1" "$rc" "1"
has "…saying Enter was not pressed" "$err" "Enter was not pressed"
is  "…the arrow was sent" "$(arrows 42)" "1"
is  "…and no Enter was" "$(bytecount "$LOG" 0d)" "0"
mode "$MODE" idle
settle

# A dialog is not somewhere to send a prompt, and a ghost is not somewhere to
# answer one.
err="$(ccdrive dialog --session-id "$U_GHOST" 2>&1)"; rc=$?
is  "dialog on a ghost is exit 5" "$rc" "5"
err="$(ccdrive answer --session-id "$U_GHOST" --option 1 2>&1)"; rc=$?
is  "answer on a ghost is exit 5" "$rc" "5"

# --- busy without a spinner ------------------------------------------------
#
# The phase the real TUI marks with nothing: an answer streaming above an
# ordinary prompt. Measured on Claude Code 2.1.247 — the spinner is drawn only
# while the model is thinking and is gone for the rest of the turn — so a state
# read that trusted the screen alone would call a working session idle for
# nearly all of its working life.

mode "$MODE" stream
sleep 1
out="$(ccdrive interrupt --session-id "$U_MAIN" --json 2>/dev/null)"
has "a streaming session with no spinner reads busy" "$out" '"was_state": "busy"'

# And the inference must never outrank the dialog. A pane that is repainting a
# permission dialog is producing output too, and a caller pins on `permission`.
mode "$MODE" idle
sleep 0.4
: > "$LOG"
mode "$MODE" permission
settle
err="$(ccdrive send --session-id "$U_MAIN" --message hi 2>&1)"; rc=$?
is  "recent output does not overrule a dialog" "$rc" "2"
has "…it is still reported as a dialog" "$err" "blocked on a dialog"
mode "$MODE" idle

# An idle session stays idle once its output has aged past the window.
settle
out="$(ccdrive interrupt --session-id "$U_MAIN" --json 2>/dev/null)"
has "a quiet session reads idle again" "$out" '"was_state": "idle"'

# --- stop -------------------------------------------------------------------
#
# A stop killed between typing "/exit" and pressing Enter leaves "/exit" in the
# composer, and the next stop used to type another after it: "/exit/exit" is no
# command, so the Enter sent it to the model as a prompt. Five sessions did that
# between 10-14 and 10-18. The stand-in never exits, so
# each stop here ends in the kill, which is what a stop that typed but did not
# get an exit falls back to anyway.

U_STOP="66666666-6666-4666-8666-666666666666"
IFS='|' read -r _ STOP_LOG _ < <(start_session drive-stop "$U_STOP")
settle
tm send-keys -t =drive-stop: -l '/exit'   # what the killed stop left behind
settle
is  "fixture: the leftover /exit is in the composer" "$(grep -o '/exit' "$STOP_LOG" | wc -l)" "1"
out="$(ccdrive stop --session-id "$U_STOP" --confirm-name drive-stop --json 2>&1)"; rc=$?
is  "stop over a leftover /exit exits 0" "$rc" "0"
is  "…submitting /exit alone, once"     "$(subs "$STOP_LOG" "/exit")" "1 equal prompt"
[[ "$(bytecount "$STOP_LOG" 15)" -gt 0 ]] && ok "…after clearing the leftover with Ctrl-U" ||
  bad "…after clearing the leftover with Ctrl-U" "no 0x15 in the log"
tm has-session -t =drive-stop 2>/dev/null && bad "…and the session is gone" "still there" ||
  ok "…and the session is gone"

# No composer to read: nothing is typed, and the kill still stops it.
U_STOP2="77777777-7777-4777-8777-777777777777"
IFS='|' read -r _ STOP2_LOG STOP2_MODE < <(start_session drive-stop-2 "$U_STOP2")
mode "$STOP2_MODE" blank
settle
out="$(ccdrive stop --session-id "$U_STOP2" --confirm-name drive-stop-2 --json 2>&1)"; rc=$?
is  "stop with no composer on screen exits 0" "$rc" "0"
is  "…typing nothing into it"           "$(wc -c < "$STOP2_LOG")" "0"
tm has-session -t =drive-stop-2 2>/dev/null && bad "…and the session is gone" "still there" ||
  ok "…and the session is gone"

# --- the guard that makes driving possible at all -------------------------
#
# `ccdrive start` lives above the driving verbs, but this check belongs with them:
# it exists because a caller discovered that a session started with no `claude`
# on PATH is created, reported healthy, and has nothing to type into. The verbs
# below are the ones that noticed.
#
# The PATH still starts with the tmux shim, so even this run of ccdrive has no
# way to reach the default server; claude is on none of these directories.

err="$(PATH="$SHIM:/usr/bin:/bin" CLAUDE_CONFIG_DIR="$ROOT/claude" "$CCDRIVE" start whatever --json 2>&1)"; rc=$?
is  "start refuses when claude is not on PATH" "$rc" "2"
has "…and names the binary"  "$err" "'claude' is not on PATH"
has "…and shows the PATH it looked on" "$err" "PATH=$SHIM:/usr/bin:/bin"
# The refusal happens before resolution, so no directory needs to exist and —
# the point — no tmux session is created to be found dead a second later.
is  "…and created nothing" "$(tm list-sessions -F '#{session_name}' 2>/dev/null | grep -c whatever || true)" "0"

# --- start: a directory, its refusals, and the permission flag ------------
#
# start takes a path to an existing directory, canonicalises it, and names the
# project for its basename. By default it passes no --permission-mode at all,
# so Claude Code's own default applies; --bypass and --plan are the two modes
# it sets. The launcher records the arguments each session was started with,
# and every "no flag" check below is paired with one that the record exists
# and carries this session's id, so an empty record cannot pass for one.

start_with() { CCDRIVE_CLAUDE_BIN="$BIN/claude-launcher" ccdrive start "$@"; }
jfield() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
launch_args() {
  local i
  for ((i = 0; i < 40; i++)); do [[ -s "$ROOT/launch-$1.args" ]] && break; sleep 0.1; done
  cat "$ROOT/launch-$1.args" 2>/dev/null
}
# The value that follows --permission-mode in a launch record, or "none".
launch_mode() { launch_args "$1" | awk 'f { print; found = 1; exit } $0 == "--permission-mode" { f = 1 } END { if (!found) print "none" }'; }
list_perms() {
  ccdrive list --json 2>/dev/null |
    python3 -c 'import json,sys; print(next((r["perms"] for r in json.load(sys.stdin) if r["name"] == sys.argv[1]), "missing"))' "$1"
}

mkdir -p "$ROOT/work/webapp"
printf 'not a directory\n' > "$ROOT/work/notes.txt"
ln -s "$ROOT/work/webapp" "$ROOT/work/link-to-webapp"
WEBAPP="$(cd "$ROOT/work/webapp" && pwd -P)"
before="$(tm list-sessions -F '#{session_name}' | sort)"

err="$(start_with "$ROOT/work/no-such-dir" --json 2>&1)"; rc=$?
is  "start refuses a path that does not exist (exit 2)" "$rc" "2"
has "…saying it does not exist" "$err" "does not exist"
err="$(start_with "$ROOT/work/notes.txt" --json 2>&1)"; rc=$?
is  "start refuses a path that is not a directory (exit 2)" "$rc" "2"
has "…saying it is not a directory" "$err" "is not a directory"
is  "…and neither refusal created a session" "$(tm list-sessions -F '#{session_name}' | sort)" "$before"

# Through a symlink, with a trailing slash: the session is named for the target.
out="$(start_with "$ROOT/work/link-to-webapp/" --json 2>"$ROOT/err")"; rc=$?
is  "start by directory exits 0" "$rc" "0"
S1="$(printf '%s' "$out" | jfield name)"; U1="$(printf '%s' "$out" | jfield session_id)"
is  "…with the directory canonicalised" "$(printf '%s' "$out" | jfield dir)" "$WEBAPP"
is  "…the project named for its basename" "$(printf '%s' "$out" | jfield project)" "webapp"
[[ "$S1" == webapp-opus-* ]] && ok "…and the session too ($S1)" || bad "…and the session too" "got [$S1]"
is  "…its pane started in that directory" "$(tm display-message -p -t "=$S1:" '#{pane_current_path}')" "$WEBAPP"
id_arg="$(launch_args "$U1" | awk 'f { print; exit } $0 == "--session-id" { f = 1 }')"
[[ "$U1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ && "$id_arg" == "$U1" ]] &&
  ok "…launched with the session id it reported" ||
  bad "…launched with the session id it reported" "reported [$U1], launched with [$id_arg]"
is  "…and no permission flag at all" "$(launch_mode "$U1")" "none"
is  "…reported as perms default" "$(printf '%s' "$out" | jfield perms)" "default"
is  "…and listed as perms default" "$(list_perms "$S1")" "default"

out="$(start_with "$WEBAPP" --bypass --json 2>/dev/null)"; rc=$?
is  "start --bypass exits 0" "$rc" "0"
S2="$(printf '%s' "$out" | jfield name)"; U2="$(printf '%s' "$out" | jfield session_id)"
is  "…launched with --permission-mode bypassPermissions" "$(launch_mode "$U2")" "bypassPermissions"
is  "…reported as perms bypassPermissions" "$(printf '%s' "$out" | jfield perms)" "bypassPermissions"
is  "…and shown as bypass in the table" "$(ccdrive list 2>/dev/null | awk -v s="$S2" '$1 == s { print $6 }')" "bypass"

out="$(start_with "$WEBAPP" --plan --json 2>/dev/null)"; rc=$?
is  "start --plan exits 0" "$rc" "0"
S3="$(printf '%s' "$out" | jfield name)"; U3="$(printf '%s' "$out" | jfield session_id)"
is  "…launched with --permission-mode plan" "$(launch_mode "$U3")" "plan"
is  "…reported as perms plan" "$(printf '%s' "$out" | jfield perms)" "plan"
is  "…and listed as perms plan" "$(list_perms "$S3")" "plan"

for s in "$S1" "$S2" "$S3"; do [[ -n "$s" ]] && tm kill-session -t "=$s" >/dev/null 2>&1; done

# --- the verbs did not disturb the rest of ccdrive ----------------------------

out="$(ccdrive list --json 2>/dev/null)"
is  "list --json still parses" "$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d))')" "2"
has "…and still reports the session id" "$out" "$U_MAIN"

kill $GHOST_PID 2>/dev/null

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0)) || exit 1
