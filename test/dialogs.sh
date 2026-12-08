#!/usr/bin/env bash
# The dialog parser, against real captured screens.
#
#   ./test/dialogs.sh          run every check
#   ./test/dialogs.sh -v       print each check as it passes
#
# No tmux, no session, no server — parse_dialog is a pure function of a screen,
# and that is the whole reason this file can exist separately from drive.sh.
# Every fixture in test/screens/ was captured from a live Claude Code pane with
# `tmux capture-pane -p`, unedited except where a comment says otherwise: the
# trust-menu*.screen ones from 2.1.293 on 2026-10-08, the auq-*.screen ones from
# 2.1.310 on 2026-10-26 (auq-review-tall's header has the organization notice
# and the scratch path replaced; auq-review-quoted is
# constructed, and says how), the model-switch*.screen ones from 2.1.322 on
# 2026-11-10 (the same lines replaced in both captures; model-switch-quoted is
# constructed, and says how), the rm-countdown*.screen ones from 2.1.327 on
# 2026-11-18 (the organization notice replaced in both), the rest from 2.1.247.
# For publication, one path line was changed in six captures and nothing else:
# the home directory in permission-trust and rm-countdown* reads /home/you, and
# the temporary directory in trust-menu* is named ccdrive-trust.*.
#
# THIS IS THE FRAGILE PART OF THE WHOLE FEATURE. The options a dialog offers
# exist nowhere but the screen — a survey of ~130k transcript records found no
# dialog-shaped record anywhere — so the parser is the only thing
# standing between "answer with any option the dialog offers, as presented" and
# a hardcoded guess. When Claude Code changes its dialog chrome, this file is
# where it should break, loudly, with a named fixture.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CCDRIVE="$ROOT/bin/ccdrive"
SCREENS="$ROOT/test/screens"
VERBOSE=0
[[ "${1:-}" == "-v" ]] && VERBOSE=1

# Load ccdrive's parser without running its dispatch. The region is delimited by
# the two landmarks below; a rename that moves either one fails here rather
# than silently testing nothing.
PARSER="$(mktemp)"
trap 'rm -f "$PARSER"' EXIT
python3 - "$CCDRIVE" "$PARSER" <<'PY'
import sys
src = open(sys.argv[1]).read()
try:
    start = src.index("SCAN_LINES=")
    end = src.index("cmd_dialog()")
except ValueError:
    sys.exit("dialogs.sh: cannot find the parser region in bin/ccdrive")
open(sys.argv[2], "w").write(src[start:end])
PY
[[ -s "$PARSER" ]] || { echo "dialogs.sh: empty parser region"; exit 1; }
# shellcheck disable=SC1090
source "$PARSER"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); ((VERBOSE)) && printf '  ok   %s\n' "$1"; return 0; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; return 0; }
is()  { [[ "$2" == "$3" ]] && ok "$1" || bad "$1" "want [$3] got [$2]"; }
has() { [[ "$2" == *"$3"* ]] && ok "$1" || bad "$1" "[$2] does not contain [$3]"; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || bad "$1" "[$2] unexpectedly contains [$3]"; }

load() { parse_dialog "$(cat "$SCREENS/$1")"; }

printf 'dialog parser — %d screens\n' "$(ls "$SCREENS" | wc -l)"

# --- a tool permission dialog, captured live ------------------------------
# The Write-tool dialog from a manual-mode session. Its second option WRAPS
# across three screen lines, which is the case that turns "as presented" into
# a truncated half-sentence if the parser reads only the first.

load permission-write.screen
is "write dialog is a dialog"        "$DIALOG_PRESENT" "1"
is "…with three options"             "${#DIALOG_KEYS[@]}" "3"
is "…keyed 1 2 3"                    "${DIALOG_KEYS[*]}" "1 2 3"
is "…drawn numbered, so answered by digit" "$DIALOG_STYLE" "numbered"
is "…with the cursor on 1"           "$DIALOG_SELECTED" "1"
is "…option 1 is Yes"                "${DIALOG_LABELS[0]}" "Yes"
is "…option 3 is No"                 "${DIALOG_LABELS[2]}" "No"
# The whole wrapped label, not its first line.
has "…the wrapped option keeps its beginning" "${DIALOG_LABELS[1]}" "Yes, and switch to accept edits"
has "…and its middle"                "${DIALOG_LABELS[1]}" "for this session"
has "…and its end"                   "${DIALOG_LABELS[1]}" "(shift+tab)"
# The question is the dialog's own preamble and NOTHING above the rule: not the
# echoed prompt, and not the diff preview of the file being written, both of
# which sit within the context window and were being collected before the rule
# became the boundary.
is  "…the question is exactly the dialog's own" "$DIALOG_QUESTION" "Do you want to create p5-probe.txt?"
[[ -n "$DIALOG_FP" ]] && ok "…and it has a fingerprint" || bad "…and it has a fingerprint" "empty"

WRITE_FP="$DIALOG_FP"

# --- an AskUserQuestion, captured live ------------------------------------
# Its chrome is a DIFFERENT footer ("Enter to select · ↑/↓ to navigate · Esc to
# cancel"), its options carry description lines underneath, and a box rule sits
# between options 4 and 5. It also contains not one phrase from the list of
# "permission dialog" wordings this parser replaced — it was read as `idle`
# while the session sat blocked on it.

load askuserquestion.screen
is "AskUserQuestion is a dialog"     "$DIALOG_PRESENT" "1"
is "…with five options"              "${#DIALOG_KEYS[@]}" "5"
is "…keyed 1 through 5"              "${DIALOG_KEYS[*]}" "1 2 3 4 5"
has "…option 1 is Red"               "${DIALOG_LABELS[0]}" "Red"
has "…option 5 survives the rule above it" "${DIALOG_LABELS[4]}" "Chat about this"
has "…the question is the question"  "$DIALOG_QUESTION" "Which colour do you prefer?"
# The user's own prompt is echoed on screen above the rule. It is not part
# of the question, and collecting it made the panel read the prompt back at the
# user as though Claude had asked it.
hasnt "…and does not swallow the echoed prompt" "$DIALOG_QUESTION" "AskUserQuestion tool"

# --- an AskUserQuestion with TWO questions, captured live on 2.1.310 -------
# Drawn as tabs under a bar, one per question and a last one to submit. Each
# question's tab is an ordinary dialog with a footer. A digit on it picks that
# option AND moves to the next tab, with no Enter (measured: "3" on the first
# tab answered it and drew the second, cursor on 1), which is why `answer`
# no longer presses Enter after a digit.

load auq-multi-q1.screen
is  "the first question's tab is a dialog" "$DIALOG_PRESENT" "1"
is  "…keyed 1 through 5"                   "${DIALOG_KEYS[*]}" "1 2 3 4 5"
has "…asking the first question"           "$DIALOG_QUESTION" "Which colour should the banner use?"
has "…under the tab bar, nothing answered" "$DIALOG_QUESTION" "☐ Colour  ☐ Size"
Q1_FP="$DIALOG_FP"

load auq-multi-q2.screen
is  "the second question's tab is a dialog" "$DIALOG_PRESENT" "1"
is  "…keyed 1 through 4"                   "${DIALOG_KEYS[*]}" "1 2 3 4"
has "…asking the second question"          "$DIALOG_QUESTION" "How large should the banner be?"
is  "…with the cursor on 1, where a stray Enter would answer it" "$DIALOG_SELECTED" "1"
[[ "$DIALOG_FP" != "$Q1_FP" ]] && ok "…and it is a different dialog from the first" \
  || bad "…and it is a different dialog from the first" "both $DIALOG_FP"

# The submit tab: NO footer anywhere, at 23 rows or at 45. Until the tab bar was
# chrome this read as idle and the session sat blocked with nobody told.
load auq-review.screen
is  "the review step is a dialog"          "$DIALOG_PRESENT" "1"
is  "…answered by digit"                   "$DIALOG_STYLE" "numbered"
is  "…offering Submit and Cancel"          "${DIALOG_LABELS[*]}" "Submit answers Cancel"
is  "…with the cursor on Submit"           "$DIALOG_SELECTED" "1"
# Its question is every answer about to be sent, the ● bullets included. A
# reader choosing Submit from a phone has to see what they are submitting.
has "…the question carries the first answer"  "$DIALOG_QUESTION" "Which colour should the banner use? → Blue"
has "…and the second"                      "$DIALOG_QUESTION" "How large should the banner be? → Large"
has "…and asks"                            "$DIALOG_QUESTION" "Ready to submit your answers?"
REVIEW_FP="$DIALOG_FP"

# A session with a name draws it in the rule under the options. The rule is not
# part of "Cancel", and is the only thing allowed below it.
load auq-review-named.screen
is  "the review step under a named rule is a dialog" "$DIALOG_PRESENT" "1"
is  "…and its last label stops at the rule" "${DIALOG_LABELS[1]}" "Cancel"

load auq-review-tall.screen
is  "the review step in a 45-row pane is a dialog" "$DIALOG_PRESENT" "1"
is  "…the same one as at 23 rows"          "$DIALOG_FP" "$REVIEW_FP"

# --- the /model switch confirmation (2.1.322) -------------------------------
# The second dialog with no footer, and no composer either: a row of ▔ above
# it and nothing below. Until 2026-11-10 it read as idle.
load model-switch.screen
is  "the model switch confirmation is a dialog" "$DIALOG_PRESENT" "1"
is  "…answered by digit"                   "$DIALOG_STYLE" "numbered"
is  "…offering the switch and the way back" "${DIALOG_LABELS[*]}" "Yes, switch to Fable 5.1 No, go back"
is  "…with the cursor on the switch"       "$DIALOG_SELECTED" "1"
# The question stops at the edge: everything a reader needs to decide, and none
# of the conversation above it.
has "…the question names the model"        "$DIALOG_QUESTION" "Switch model?"
has "…and what the switch costs"           "$DIALOG_QUESTION" "means the full history gets re-read."
hasnt "…and stops at the edge"             "$DIALOG_QUESTION" "▔"
hasnt "…above the conversation"            "$DIALOG_QUESTION" "Baked"
SWITCH_FP="$DIALOG_FP"

load model-switch-tall.screen
is  "the model switch in a 45-row pane is a dialog" "$DIALOG_PRESENT" "1"
is  "…the same one as at 24 rows"          "$DIALOG_FP" "$SWITCH_FP"

# --- the trust dialog, OLDER layout -----------------------------------------
# Two options, both labels containing a comma — the character that made the
# flat comma-separated array type unusable for options.
#
# This is the screen as it was drawn when the parser was written: numbered,
# "Yes" first and highlighted. Claude Code no longer draws it — see the menu
# below, which is what 2.1.250 and later show. It stays because the numbered
# shape is still how every tool permission dialog is drawn, and a parser that
# stopped reading it would be a regression this file should name.

load permission-trust.screen
is "trust dialog is a dialog"        "$DIALOG_PRESENT" "1"
is "…with two options"               "${#DIALOG_KEYS[@]}" "2"
is "…and a comma inside a label stays inside it" "${DIALOG_LABELS[0]}" "Yes, I trust this folder"
is "…second option intact"           "${DIALOG_LABELS[1]}" "No, exit"

# --- the trust dialog as it is drawn now: a menu with NO numbers -----------
# Captured on 2.1.293 from a fresh `git init` directory. The menu has nothing
# but the ❯ cursor to key on, "No, exit" is first and highlighted, and the
# whole screen sits at the TOP of the pane. Until this parser learned the shape,
# `ccdrive list` read this session as idle, `ccdrive dialog` said there was no dialog,
# and a `ccdrive send` into it pressed the Enter that picked "No, exit".

load trust-menu.screen
is  "the trust menu is a dialog"         "$DIALOG_PRESENT" "1"
is  "…drawn as a cursor menu"            "$DIALOG_STYLE" "cursor"
is  "…with two options"                  "${#DIALOG_KEYS[@]}" "2"
is  "…keyed by position, 1 and 2"        "${DIALOG_KEYS[*]}" "1 2"
is  "…No, exit first"                    "${DIALOG_LABELS[0]}" "No, exit"
is  "…then Yes"                          "${DIALOG_LABELS[1]}" "Yes, I trust this folder"
is  "…with the cursor on No"             "$DIALOG_SELECTED" "1"
# The preamble is the decision: which folder. It is above the options by more
# than the 8 lines a numbered dialog gets, and the rule still bounds it.
has "…the question names the folder"    "$DIALOG_QUESTION" "/tmp/ccdrive-trust.uNMiBC/prj/zz-trust-plain"
has "…and asks the question"            "$DIALOG_QUESTION" "Quick safety check"
TRUST_FP="$DIALOG_FP"

load trust-menu-moved.screen
is  "after one Down the cursor is on Yes" "$DIALOG_SELECTED" "2"
is  "…and it is the same dialog"         "$DIALOG_FP" "$TRUST_FP"

# A repo whose .claude/settings.json pre-approves tools and directories. The
# warnings continue on lines indented to exactly the column the menu labels
# start at, so "an indented line is an option" would have read them as two
# more choices; the menu is only the block next to the cursor.
load trust-menu-grants.screen
is  "the grants variant still has two options" "${#DIALOG_KEYS[@]}" "2"
has "…and the question carries what is pre-approved" "$DIALOG_QUESTION" "pre-approves 2 tool permissions"
has "…including the rules themselves"   "$DIALOG_QUESTION" "Bash(npm test)"
has "…and the extra directory"          "$DIALOG_QUESTION" "../shared"
[[ "$DIALOG_FP" != "$TRUST_FP" ]] && ok "…and it is a different dialog from the plain one" \
  || bad "…and it is a different dialog from the plain one" "both $DIALOG_FP"

# A pane any taller than ~40 rows: the screen at the top, blank rows beneath.
# The window is counted from the last row with anything on it.
parse_dialog "$(cat "$SCREENS/trust-menu.screen"; printf '\n%.0s' {1..60})"
is  "a trust menu above 60 blank rows is still a dialog" "$DIALOG_PRESENT" "1"
is  "…the same one"                      "$DIALOG_FP" "$TRUST_FP"

# --- what must NOT be a cursor menu ---------------------------------------
# Both edited from the captures above; each comment says how.

# The trust screen QUOTED in a conversation, above an idle composer: a session
# discussing ccdrive prints exactly this. The footer text is on screen, but it is
# not the last thing there — the composer is.
parse_dialog "$(cat "$SCREENS/trust-menu.screen" "$SCREENS/not-a-dialog-idle.screen")"
is  "a quoted trust screen above a composer is not a dialog" "$DIALOG_PRESENT" "0"

# A line under the cursor that is LESS indented than the labels is not an
# option of this menu, so the block is not a menu at all.
parse_dialog "$(sed 's/^   Yes, I trust this folder$/ Yes, I trust this folder/' "$SCREENS/trust-menu.screen")"
is  "a shallower line under the cursor is not a menu" "$DIALOG_PRESENT" "0"

# --- what must NOT be a dialog --------------------------------------------
# The reason the footer is the marker and the question is not. This screen is a
# model's own answer: three numbered options, consecutively numbered from one,
# under the sentence "Do you want to proceed?". Every phrase-based test reads it
# as a dialog. A false `permission` makes a caller refuse every prompt sent
# to a session that is not blocked on anything.

load not-a-dialog-numbered-answer.screen
is "a numbered answer is not a dialog" "$DIALOG_PRESENT" "0"
is "…and offers no options"            "${#DIALOG_KEYS[@]}" "0"

load not-a-dialog-idle.screen
is "an idle prompt is not a dialog"    "$DIALOG_PRESENT" "0"

# The review step QUOTED above an idle composer: constructed from
# auq-review.screen with its trailing blank row dropped, then the same
# session's composer as it drew it after the turn. The tab bar is inside the
# window, so the gate passes; only "nothing but rules below the options" says no.
load auq-review-quoted.screen
grep -qE "$DIALOG_TABS_RE" <<<"$(screen_tail < "$SCREENS/auq-review-quoted.screen")" &&
  ok "fixture: the quoted tab bar is inside the scan window" ||
  bad "fixture: the quoted tab bar is inside the scan window"
is "a quoted review step above a composer is not a dialog" "$DIALOG_PRESENT" "0"

# Without the bar, Submit and Cancel are a numbered list like any other.
parse_dialog "$(grep -v '✔ Submit' "$SCREENS/auq-review.screen")"
is "the review step without its tab bar is not a dialog" "$DIALOG_PRESENT" "0"

# The model switch QUOTED above an idle composer: constructed from
# model-switch.screen, all 24 rows, then the last six rows the same session drew
# at its idle prompt once the switch was made. The edge is inside the window, so
# the gate passes; only "nothing but rules below the options" says no.
load model-switch-quoted.screen
grep -qE "$DIALOG_EDGE_RE" <<<"$(screen_tail < "$SCREENS/model-switch-quoted.screen")" &&
  ok "fixture: the quoted edge is inside the scan window" ||
  bad "fixture: the quoted edge is inside the scan window"
is "a quoted model switch above a composer is not a dialog" "$DIALOG_PRESENT" "0"

# One clause at a time, each of which is all that tells the screen from a
# numbered list.
SWITCH="$(cat "$SCREENS/model-switch.screen")"
EDGE_ROW="$(grep -m1 '▔' <<<"$SWITCH")"
parse_dialog "$(grep -v '▔' <<<"$SWITCH")"
is "the model switch without its edge is not a dialog" "$DIALOG_PRESENT" "0"
parse_dialog "${SWITCH/"$EDGE_ROW"/"${EDGE_ROW//▔/─}"}"
is "…nor under a rule where the edge was"  "$DIALOG_PRESENT" "0"
parse_dialog "${SWITCH/"$EDGE_ROW"/"$EDGE_ROW"$'\n'"${EDGE_ROW//▔/─}"}"
is "…nor with a rule between the edge and the options" "$DIALOG_PRESENT" "0"
parse_dialog "${SWITCH/"$EDGE_ROW"/"$EDGE_ROW x"}"
is "…nor under an edge with text in it"    "$DIALOG_PRESENT" "0"
parse_dialog "${SWITCH/"     2. No, go back"/"     3. No, go back"}"
is "…nor with options that are not a run"  "$DIALOG_PRESENT" "0"
parse_dialog "${SWITCH/"   ❯ 1. Yes"/"   ❯ 3. Yes"}"
is "…nor with a run that does not start at 1" "$DIALOG_PRESENT" "0"
parse_dialog "$SWITCH"$'\n'"❯ "
is "…nor with a composer line under it"    "$DIALOG_PRESENT" "0"
parse_dialog "$SWITCH"$'\n'"$(printf '─%.0s' {1..60}) zz-name ─"
is "a named rule under it is still a dialog" "$DIALOG_PRESENT" "1"

# --- the fingerprint ------------------------------------------------------

load permission-write.screen
is "the same screen fingerprints the same" "$DIALOG_FP" "$WRITE_FP"
load askuserquestion.screen
[[ "$DIALOG_FP" != "$WRITE_FP" ]] && ok "different dialogs fingerprint differently" \
  || bad "different dialogs fingerprint differently" "both $DIALOG_FP"

# Moving the selection cursor is not a different dialog: a caller that read the
# options and a human who pressed ↓ before deciding are looking at the same
# question, and refusing that as dialog_gone would be refusing the normal case.
orig="$(cat "$SCREENS/permission-write.screen")"
moved="$(printf '%s' "$orig" | sed 's/^ ❯ 1\. Yes$/   1. Yes/; s/^   3\. No$/ ❯ 3. No/')"
parse_dialog "$orig";  a="$DIALOG_FP"
parse_dialog "$moved"; b="$DIALOG_FP"; sel="$DIALOG_SELECTED"
is "moving the cursor does not change the fingerprint" "$b" "$a"
is "…but the reported selection follows it" "$sel" "3"

# A dialog whose options changed IS a different dialog, which is the whole
# point of the fingerprint.
relabelled="$(printf '%s' "$orig" | sed 's/^   3\. No$/   3. No, and stop/')"
parse_dialog "$relabelled"
[[ "$DIALOG_FP" != "$a" ]] && ok "a changed option changes the fingerprint" \
  || bad "a changed option changes the fingerprint" "still $a"

# --- a countdown in the question --------------------------------------------
# Claude Code's dangerous-rm prompt, asked under bypassPermissions, captured
# live from a Sonnet session on a private tmux server at 100x40 after
# "cd junk && rm -rf *": once at 1:59 and again three seconds later, by which
# time the clock read 1:56 and the ● above the rule had blinked. The clock is
# redrawn every second, and a fingerprint that hashed it was stale a second
# after it was read, so no answer could ever land (2026-11-16).

load rm-countdown.screen
is  "the rm prompt is a dialog"              "$DIALOG_PRESENT" "1"
is  "…drawn numbered"                         "$DIALOG_STYLE" "numbered"
is  "…keyed 1 2"                              "${DIALOG_KEYS[*]}" "1 2"
is  "…Yes then No"                            "${DIALOG_LABELS[*]}" "Yes No"
is  "…with the cursor on Yes"                 "$DIALOG_SELECTED" "1"
has "…its question names the target"          "$DIALOG_QUESTION" "/home/you/.local/state/rmprobe-110857/*"
# Reported as presented: the clock is masked in the fingerprint only.
has "…and keeps the clock it was read with"   "$DIALOG_QUESTION" "block this request in 1:59, to avoid"
hasnt "…not the placeholder"                  "$DIALOG_QUESTION" "<countdown>"
RM_FP="$DIALOG_FP"
RM="$(cat "$SCREENS/rm-countdown.screen")"

load rm-countdown-later.screen
has "three seconds later the clock reads 1:56" "$DIALOG_QUESTION" "in 1:56,"
is  "…and it is the same dialog"              "$DIALOG_FP" "$RM_FP"

# The binary's other form, for reduced motion.
parse_dialog "${RM/in 1:59,/in about 2 minutes,}"
is  "\"about 2 minutes\" is the same dialog"   "$DIALOG_FP" "$RM_FP"
parse_dialog "${RM/in 1:59,/in about 1 second,}"
is  "…and so is \"about 1 second\""           "$DIALOG_FP" "$RM_FP"

# The mask hides the clock and nothing else: the same prompt about a different
# target is a different question.
parse_dialog "${RM//rmprobe-110857/elsewhere}"
[[ "$DIALOG_FP" != "$RM_FP" ]] && ok "a different target is a different dialog" \
  || bad "a different target is a different dialog" "both $DIALOG_FP"

# Only that sentence, worded exactly so. Reworded, the clock is hashed again,
# so a tick is a different dialog and answers are refused: the safe failure.
reworded="${RM/automatically block/automatically deny}"
parse_dialog "$reworded";                   rw1="$DIALOG_FP"
parse_dialog "${reworded/in 1:59,/in 1:58,}"; rw2="$DIALOG_FP"
[[ "$rw1" != "$rw2" ]] && ok "a reworded countdown is not masked" \
  || bad "a reworded countdown is not masked" "both $rw1"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0)) || exit 1
