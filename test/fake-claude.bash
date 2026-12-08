# A stand-in for the Claude Code TUI, for driving tests.
#
# It is not a simulator. It reproduces exactly the four things ccdrive's driving
# verbs actually depend on, and nothing else:
#
#   1. it puts the tty in the raw, no-echo mode a TUI uses — including icrnl
#      OFF, which is load-bearing: with the default line discipline the tty
#      rewrites an incoming CR to LF before anything sees it, and the log could
#      not tell `paste-buffer -r` (newlines arrive as LF) from the default or
#      `-p` (newlines rewritten to CR). Every byte assertion about the send path
#      would pass either way. It also still REQUESTS bracketed-paste mode even
#      though ccdrive no longer sends `-p`, so that a regression to `-p` puts the
#      markers back in the log where drive.sh will see them;
#   2. it appends every raw byte it receives to a log, so a test can assert what
#      arrived, in order, including the escape sequences;
#   3. it paints a screen matching one of ccdrive's state regexes, switchable at any
#      moment through a mode file, so busy/permission/idle are reachable from a
#      test rather than only from a real session's timing;
#   4. it leaves "busy" when it receives a lone Escape, which is the behaviour
#      `ccdrive interrupt` claims to have caused.
#
# It is invoked through a symlink to bash named `claude` (see the harness), so
# /proc/<pid>/comm reads `claude` and ccdrive's process-tree detection finds it. A
# plain `#!/usr/bin/env bash` script would leave comm as `bash` and be invisible
# to the very code under test.
#
# TWO WAYS THIS GOES WRONG, both found the hard way:
#
#   * whatever reads stdin must be in the pane's FOREGROUND. A background job in
#     a non-interactive shell has its stdin redirected from /dev/null, so a
#     backgrounded reader captures nothing and every delivery assertion passes
#     vacuously. The painter is the background half; the reader is not.
#   * the tty must be out of canonical mode. In cooked mode the line discipline
#     holds bytes until a newline, so a lone Escape — the entire payload of
#     `ccdrive interrupt` — never arrives at all, and the test reads as a broken
#     interrupt rather than as a broken fixture.
#
# Since the composer read-back (2026-10-14) it also draws a COMPOSER under the
# idle, busy and stream screens — test/fake-composer.py replays the log and
# draws what a real one would hold, with the real chrome, so `ccdrive send` reads
# back what actually arrived. "<mode file>.fault" injects the faults a real
# send has been measured to suffer (see that file).
#
#   $1  log file — raw stdin, appended
#   $2  mode file — "idle" | "busy" | "stream" | "permission" | "trust" |
#       "trust-frozen" | "blank" | "permission-live" | "permission-cursor" |
#       "auq", read continuously. "blank" draws nothing at all: a screen with
#       no composer on it. "permission" ignores every key; the three after
#       "blank" take keys the way 2.1.310 was measured to (see the painter).
#   $3  pid file — this process's pid, for the harness's registry entry

LOG="$1"
MODE="$2"
printf '%s' "$$" > "$3"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

stty -echo -icanon -icrnl min 1 time 0 2>/dev/null
# Read here, in the foreground: the painter below is a background job, and its
# stdin is /dev/null, so it could not ask the terminal itself.
read -r ROWS COLS < <(stty size 2>/dev/null)
ROWS="${ROWS:-40}"; COLS="${COLS:-100}"
printf '\033[?2004h'

# The composer block, as fake-composer.py draws it from everything received.
composer() { python3 "$HERE/fake-composer.py" "$LOG" "$MODE.fault" "$COLS" "$ROWS" 2>/dev/null; }

# The painter. Background, because it needs no stdin — and because the reader
# below has to be the foreground process to get any.
(
  last=""
  while :; do
    m="$(cat "$MODE" 2>/dev/null)"

    # A real TUI ends its turn on Escape. The marker is a lone 0x1b as the last
    # byte received. Under `paste-buffer -r` a send carries no escape bytes at
    # all, so this is unambiguous; it also held for the bracketed paste this
    # used to receive, where 0x1b appeared but never last, because that stream
    # ended with the "~" of ESC[201~ and then the CR.
    if [[ "$m" == busy ]] &&
       [[ "$(tail -c 1 "$LOG" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == "1b" ]]; then
      printf 'idle' > "$MODE"
      m=idle
    fi

    # "stream" is the phase the real TUI marks with nothing at all: text
    # arriving above an ordinary composer prompt, no spinner anywhere. It
    # repaints every tick rather than only on change, because the whole point
    # is that the only evidence is that output is still happening.
    if [[ "$m" == stream ]]; then
      last="$m"
      printf '\033[2J\033[999;1H'
      printf 'an essay continues to arrive, one chunk at a time\r\n%s\r\n' "$(composer)"
      sleep 0.2
      continue
    fi

    # Dialogs that take keys, as Claude Code 2.1.310 was measured to on
    # 2026-10-26. Each counts the bytes that arrived since the mode was entered
    # (so the log is emptied BEFORE the mode is set), and a confirmed answer is
    # written to "<mode file>.chosen" and the stand-in goes idle.
    #
    #   permission-live    a digit IS the answer, no Enter; an Enter confirms
    #                      the highlighted option, which is option 1
    #   permission-cursor  a digit only moves the cursor and Enter confirms.
    #                      No version measured draws this; it is the shape
    #                      `answer`'s one remaining Enter exists for
    #   auq                a two-question AskUserQuestion: a digit answers the
    #                      tab it is on and draws the next, an Enter answers it
    #                      with its first option, and the third tab is the
    #                      review step, drawn with NO footer. Its "1" submits
    #                      and "2" cancels. .chosen holds the answers and the
    #                      outcome, so a stray Enter shows up as an answer
    #                      nobody gave.
    if [[ "$m" == permission-live || "$m" == permission-cursor || "$m" == auq ]]; then
      [[ "$m" == "${entered:-}" ]] || { entered="$m"; kbase="$(stat -c %s "$LOG" 2>/dev/null || echo 0)"; }
      plabels=("Yes" "Yes, and do not ask again" "No, and tell Claude what to do differently (esc)")
      qlabels=("Red Green Blue" "Small Large")
      sel=1; stage=0; answers=(); chosen=""
      for tok in $(tail -c +"$((kbase + 1))" "$LOG" 2>/dev/null | od -An -tx1 -v | tr -s ' \n' ' '); do
        case "$tok" in
          3[1-9]) k=$(( 16#$tok - 16#30 )) ;;
          0d)     k=0 ;;
          *)      continue ;;
        esac
        case "$m" in
          permission-live)
            ((k == 0)) && k=$sel
            ((k <= 3)) && { chosen="${plabels[$((k - 1))]}"; break; } ;;
          permission-cursor)
            if ((k == 0)); then chosen="${plabels[$((sel - 1))]}"; break; fi
            ((k <= 3)) && sel=$k ;;
          auq)
            if ((stage < 2)); then
              read -r -a opts <<<"${qlabels[$stage]}"
              ((k == 0)) && k=1
              ((k <= ${#opts[@]})) && { answers+=("${opts[$((k - 1))]}"); stage=$((stage + 1)); }
            else
              ((k == 0)) && k=1
              ((k == 1)) && { chosen="${answers[*]} submitted"; break; }
              ((k == 2)) && { chosen="${answers[*]} declined"; break; }
            fi ;;
        esac
      done
      if [[ -n "$chosen" ]]; then
        printf '%s' "$chosen" > "$MODE.chosen"
        printf 'idle' > "$MODE"
        m=idle
      elif [[ "$m:$sel:$stage" != "$last" ]]; then
        last="$m:$sel:$stage"
        printf '\033[2J\033[999;1H'
        if [[ "$m" == auq ]]; then
          tick=("☐" "☐"); for ((i = 0; i < stage; i++)); do tick[$i]="☒"; done
          printf '%s\r\n' "────────────────────────────────────────────────" \
            "←  ${tick[0]} Colour  ${tick[1]} Size  ✔ Submit  →" ""
          case "$stage" in
            0) printf '%s\r\n' "Which colour should the banner use?" "" "❯ 1. Red" "  2. Green" "  3. Blue" \
                 "" "Enter to select · Tab/Arrow keys to navigate · Esc to cancel" ;;
            1) printf '%s\r\n' "How large should the banner be?" "" "❯ 1. Small" "  2. Large" \
                 "" "Enter to select · Tab/Arrow keys to navigate · Esc to cancel" ;;
            *) printf '%s\r\n' "Review your answers" "" \
                 " ● Which colour should the banner use?" "   → ${answers[0]}" \
                 " ● How large should the banner be?" "   → ${answers[1]}" "" \
                 "Ready to submit your answers?" "" "❯ 1. Submit answers" "  2. Cancel" \
                 "──────────────────────────────────── drive-main ─" ;;
          esac
        else
          printf 'Do you want to proceed?\r\n'
          for i in 1 2 3; do
            if ((i == sel)); then printf ' ❯ %d. %s\r\n' "$i" "${plabels[$((i - 1))]}"
            else printf '   %d. %s\r\n' "$i" "${plabels[$((i - 1))]}"
            fi
          done
          printf 'Enter to confirm · Esc to cancel\r\n'
        fi
        sleep 0.2
        continue
      else
        sleep 0.2
        continue
      fi
    fi
    entered=""

    # "trust" is the folder-trust screen as Claude Code 2.1.293 draws it: a
    # menu with NO numbers, drawn from the TOP of the pane, so in this 40-row
    # pane every row under it is blank — the case ccdrive's screen_tail exists for.
    # Its cursor is driven by the bytes that arrive since the mode was entered,
    # as the real one is: an arrow moves it and WRAPS (measured: Down from the
    # last option lands on the first), and a CR confirms whatever it is on,
    # writing that label to "<mode file>.chosen" and going idle.
    # "trust-frozen" draws the same menu and ignores every key: the TUI that
    # does not respond, which `answer` must meet without pressing Enter.
    if [[ "$m" == trust || "$m" == trust-frozen ]]; then
      labels=("No, exit" "Yes, I trust this folder")
      [[ "$last" == trust* ]] || base="$(stat -c %s "$LOG" 2>/dev/null || echo 0)"
      sel=0; chosen=""
      if [[ "$m" == trust ]]; then
        for tok in $(tail -c +"$((base + 1))" "$LOG" 2>/dev/null | od -An -tx1 -v |
                     tr -s ' \n' ' ' | sed -E 's/1b (5b|4f) 42/D/g; s/1b (5b|4f) 41/U/g'); do
          case "$tok" in
            D)  sel=$(( (sel + 1) % 2 )) ;;
            U)  sel=$(( (sel + 1) % 2 )) ;;
            0d) chosen="${labels[$sel]}"; break ;;
          esac
        done
      fi
      if [[ -n "$chosen" ]]; then
        printf '%s' "$chosen" > "$MODE.chosen"
        printf 'idle' > "$MODE"
        m=idle
      elif [[ "$m:$sel" != "$last" ]]; then
        last="$m:$sel"
        printf '\033[2J\033[H'
        printf '%s\r\n' "────────────────────────────────────────────────" \
          " Accessing workspace:" "" " /home/you/prj/zz-trust" "" \
          " Quick safety check: Is this a project you created or one you trust?" "" \
          " Security guide" ""
        for i in 0 1; do
          if ((i == sel)); then printf ' ❯ %s\r\n' "${labels[$i]}"
          else printf '   %s\r\n' "${labels[$i]}"
          fi
        done
        printf '\r\n Enter to confirm · Esc to cancel\r\n'
        sleep 0.2
        continue
      else
        sleep 0.2
        continue
      fi
    fi

    # The composer is redrawn when anything it is drawn from changes: the log,
    # or the fault file. Asking python only then keeps an idle stand-in idle.
    comp=""
    if [[ "$m" == idle || "$m" == busy ]]; then
      sig="$(stat -c '%s %y' "$LOG" "$MODE.fault" 2>/dev/null | tr '\n' ' ')"
      if [[ "$sig" != "${lastsig:-}" ]]; then
        lastsig="$sig"
        lastcomp="$(composer)"
      fi
      comp="${lastcomp:-}"
    fi
    if [[ "$m|$comp" != "$last" ]]; then
      last="$m|$comp"
      # Clear, then draw from the BOTTOM. Both halves matter. Without the clear,
      # a screen that was once "permission" stays matchable forever and every
      # later state read is wrong. And ccdrive reads only the last SCAN_LINES rows
      # (30 of a 40-row pane) precisely so conversation text cannot
      # false-positive — a stand-in that painted at the top would be outside
      # every state read, and the harness would report ccdrive blind when it is the
      # fixture that is in the wrong place. A real TUI's prompt and dialogs are
      # at the bottom; \033[999;1H puts these there by scrolling.
      printf '\033[2J\033[999;1H'
      case "$m" in
        # Matches BUSY_RE: an ellipsis followed by a parenthesised timer. The
        # gerund is randomised in the real thing and is not what ccdrive matches on.
        busy)       printf '* Baking… (18s · ↓ 1.3k tokens · esc to interrupt)\r\n%s\r\n' "$comp" ;;
        # A dialog in the shape ccdrive's parser requires: a question, a
        # consecutively numbered option run, and — the part that is not
        # decoration — the footer. ccdrive does not decide "this is a dialog" from
        # the wording, because a model's own answer says "Do you want to
        # proceed?" above a numbered list all the time; it decides from the
        # chrome. A stand-in without the footer is not a dialog, and should not
        # be treated as one.
        permission) printf 'Do you want to proceed?\r\n ❯ 1. Yes\r\n   2. Yes, and do not ask again\r\n   3. No, and tell Claude what to do differently (esc)\r\nEnter to confirm · Esc to cancel\r\n' ;;
        blank)      ;;
        *)          printf '%s\r\n' "$comp" ;;
      esac
    fi
    sleep 0.2
  done
) &

# Not `exec cat`: exec would replace this process and /proc/<pid>/comm would
# become "cat", making the stand-in invisible to the detection under test. It
# stays a resident `claude` with a reader as its child.
cat >> "$LOG"
