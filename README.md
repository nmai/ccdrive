# ccdrive

ccdrive starts Claude Code sessions in tmux, reads their screens, and types into them. It is one bash script with eight verbs. Every verb but `attach` can answer in JSON, so a program can drive a session through it as well as a person can.

## Why

<!-- DRAFT: owner to rewrite in their own words -->
Claude Code's terminal UI has no API for a program running beside it. I wanted sessions that run unattended and still get their questions answered, so something had to read the screen, decide what state each session was in, and type into it without garbling the message or answering the wrong dialog. Doing that was half the work. The other half, proving it was done right, is most of this repository: a stand-in Claude that records every byte it receives, and dialog screens recorded from real sessions.

## Requirements and install

- Linux. ccdrive reads `/proc` to find Claude in a pane's process tree.
- tmux. It was developed against 3.4.
- bash 4.4 or later, awk, grep, pgrep.
- python3, for `--json`, for `send` (it reads the composer back before it submits) and for `answer --text`. The human tables do not need it.
- `claude` on PATH, or its absolute path in `CCDRIVE_CLAUDE_BIN`. `start` refuses (exit 2) when it cannot find it.

There is nothing to build. Put `bin/` on your PATH:

```bash
export PATH="/path/to/ccdrive/bin:$PATH"
```

## A walk-through

Every block in this section is real output, captured inside a sandbox against the stand-in Claude in `test/`, with the test suite's shorter settle times. The stand-in does nothing on its own, so between commands it was switched to its dialog screen (before `dialog`) and to its busy screen (before `interrupt`). The dialog is the stand-in's.

Start a session in a directory. The project name is the directory's basename. No permission flag is passed, so Claude Code's own default applies:

```console
$ ccdrive start ./webapp
started webapp-opus-89f0  (webapp · opus · default)
  attach:  tmux attach -t webapp-opus-89f0
  resume:  claude --resume 89f05dbf-3389-435c-abc7-3f1f533641d1
$ ccdrive list
SESSION           PROJECT  MODEL  STATE  QUIET  PERMS    ATTACHED
webapp-opus-89f0  webapp   opus   idle   3s     default  no
```

`STATE` is `busy`, `permission` (blocked on a dialog), `idle`, `empty` (an exited pane, or a bare shell after Claude exited) or the name of some other program. When a session reads `permission`, read the dialog, then answer it with the fingerprint you were shown:

```console
$ ccdrive dialog webapp-opus-89f0
webapp-opus-89f0 — Do you want to proceed?
  ❯ 1. Yes
    2. Yes, and do not ask again
    3. No, and tell Claude what to do differently (esc)
  fingerprint 3f321d3919836486
$ ccdrive answer webapp-opus-89f0 --option 1 --expect 3f321d3919836486
answered 1 on webapp-opus-89f0
  was: Do you want to proceed?
```

If a different dialog has replaced that one by the time you answer, `--expect` makes `answer` refuse (exit 6) with nothing sent. Send a prompt, stop the turn, stop the session:

```console
$ ccdrive send webapp-opus-89f0 "run the tests and tell me what failed"
sent 1 line(s) to webapp-opus-89f0  (idle -> busy)
$ ccdrive interrupt webapp-opus-89f0
interrupted webapp-opus-89f0  (busy -> idle)
$ ccdrive stop webapp-opus-89f0
stopped webapp-opus-89f0
```

`attach` is the one verb that needs your terminal. The same calls with `--session-id <uuid>` and `--json` are what a program uses; [docs/reference.md](docs/reference.md) has every shape, captured the same way.

## Three problems

**Is the session working?** The spinner, `<glyph> <Gerund>… (18s · …)`, is drawn only while the model is thinking. Once it streams text there is no marker on screen, and on Claude Code 2.1.247 a 60-second turn read busy for about two seconds. So `claude_panes_state` decides in order: a dialog on screen is `permission`, the spinner is `busy`, and failing both, a window that produced output in the last `CCDRIVE_BUSY_ACTIVITY_S` seconds (default 3, from tmux's `#{window_activity}`) is `busy` too. The activity check comes last because it is an inference, and it must never overrule a dialog. `interrupt` polls for longer than that window, because the Escape itself makes the pane repaint. Covered by the "busy without a spinner" section of `test/drive.sh`.

**Is this a dialog, or the model writing a numbered list?** Keying on wording fails both ways: an `AskUserQuestion` asking "Which colour do you prefer?" has none of a permission prompt's phrases, and a model's answer ending "Do you want to proceed?" above a numbered list has all of them. `parse_dialog` keys on chrome instead: a footer (`Enter to confirm · Esc to cancel` and its variants) under a run of options numbered from 1, with the question bounded by the rule drawn above the dialog. The folder-trust menu has the footer but no numbers, so it must have exactly one `❯` cursor line, aligned options, and the footer as the last line on screen. Two screens draw no footer, and each has its own chrome: the review step of a multi-question `AskUserQuestion` (a tab bar) and `/model`'s switch confirmation (a row of `▔`). `test/dialogs.sh` runs the parser over the 19 screens in `test/screens/`, including ones that must not parse: a numbered answer, and dialogs quoted above an idle composer.

**Did the message arrive intact?** `send` pastes with `tmux paste-buffer -r`, so newlines arrive as LF and only the final Enter submits. It pastes in pieces of at most 400 characters, because Claude Code treats one input over 800 characters as a paste and wraps it in `<pasted_content>` tags. Pieces have been seen to arrive garbled, so `pane_paste_submit` reads the composer back (`composer_read`) before it presses Enter: no paste placeholder the message did not contain, no shell mode unless the message starts with `!`, the right last line, the right visible text. On a mismatch it clears the composer with Ctrl-E and Ctrl-U/Backspace, never Ctrl-C, pastes once more in smaller pieces, and then exits 7 with nothing submitted. The read-back section of `test/drive.sh` covers each check with faults injected into the stand-in's composer.

## How it is tested

`test/dialogs.sh` (108 checks) loads `parse_dialog` out of `bin/ccdrive` and runs it over the screens in `test/screens/`, captured from live Claude Code panes; two are constructed from captures, and the file says how. No tmux is involved. It finds the parser by two landmarks and fails if either moves, rather than testing nothing.

`test/drive.sh` (288 checks, about three and a half minutes) runs the verbs against a private tmux server and a stand-in Claude. `test/fake-claude.bash` runs under a symlink to bash named `claude`, so the process-tree walk finds it. It puts the tty in raw mode, logs every byte it receives, and paints idle, busy, streaming, dialog and folder-trust screens from a mode file. `test/fake-composer.py` replays that log to draw the composer as Claude Code does, so the read-back reads what actually arrived.

What stops a check from passing vacuously:

- The stand-in's reader runs in the foreground. A backgrounded reader gets `/dev/null` as stdin, and every delivery check would pass on nothing.
- The stand-in turns `icrnl` off. With it on, the tty rewrites CR to LF, and the byte checks could not tell `-r` from the default.
- The stand-in still asks for bracketed paste, so a regression to `-p` puts the markers in the byte log, where two checks look for them.
- Fixtures assert their own setup first, such as "the shell is listed before the live session" and "the quoted tab bar is inside the scan window".
- "Nothing was typed" checks read the stand-in's byte log, which earlier checks prove receives what is sent. The check that `start` passed no permission flag is paired with one proving the launch record exists and carries the session's id.

The private socket rule. On 2026-08-28 a test harness pointed at a private tmux server through `TMUX_TMPDIR`, a later step unset it, and a bare `tmux kill-server` in its EXIT trap killed all 15 live sessions on the machine. So `drive.sh` runs ccdrive with a PATH whose first entry is a tmux shim that execs the real tmux with `-S "$SOCK"`, every tmux call in the file names `-S "$SOCK"` itself, and the cleanup trap kills a server only while `$SOCK` is still the path the run created.

## Limits

- Linux only, and developed against tmux 3.4.
- Pinned to the Claude Code screens it was measured on. The comments and [docs/field-notes.md](docs/field-notes.md) cite 2.1.221, 2.1.247, 2.1.250, 2.1.277, 2.1.278, 2.1.281, 2.1.293, 2.1.299, 2.1.300, 2.1.310, 2.1.322, 2.1.326 and 2.1.327. The recorded screens are from 2.1.247, 2.1.293, 2.1.310, 2.1.322 and 2.1.327. This snapshot's own test runs use the stand-in and those screens.
- Where it breaks when the UI changes: new dialog chrome should fail `test/dialogs.sh` on a named fixture, and in a live session shows as a blocked session that reads `idle`. New composer chrome makes `send` refuse, before typing when it finds no composer (exit 2), or after typing with nothing submitted (exit 7). If Claude Code stopped treating LF as insert and CR as submit, a multi-line send would arrive as several messages. A reworded countdown on the dangerous-rm prompt makes answers to it refused.
- It types into live sessions. `send`, `answer`, `interrupt` and `stop` put keys into a real Claude Code session. Refusals come before anything is typed wherever they can; exit 7 is the one that comes after.
- `--bypass` starts Claude with `--permission-mode bypassPermissions`, so tools run without asking. In such a session a message that starts with `!` runs as a shell command. Use it only where that is acceptable.
- When no tmux server is running, `start` starts one as a child of its caller. If the caller is a systemd service, the server and every session in it die with that service.

## Provenance

Cut down from a larger private tool I use daily; this is a snapshot of its driving core. Built through coding agents, with me designing, directing and reviewing.

## Command reference

```
ccdrive start <dir> [model] [--bypass|--plan] [--json] [-- <claude args>]
ccdrive list [--json]
ccdrive dialog <session> | --session-id <uuid> [--json]
ccdrive answer <session> | --session-id <uuid> --option <key> [--expect <fp>] [--text <t>|--stdin] [--json]
ccdrive send <session> <message> | --session-id <uuid> [--message <text>|--stdin] [--json]
ccdrive interrupt <session> | --session-id <uuid> [--json]
ccdrive stop <session> | --session-id <uuid> [--confirm-name <name>] [--json]
ccdrive attach <session>
```

Exit codes: 0 success, 1 operational failure, 2 refused, 3 `--confirm-name` mismatch, 4 no such session id, 5 live but no pane to type into, 6 the dialog changed or went away, 7 the message did not arrive intact and was not submitted. `ccdrive --help` has the details. [docs/reference.md](docs/reference.md) has the JSON shapes, configuration and metadata, [docs/field-notes.md](docs/field-notes.md) the measured behaviour behind the code, and [CLAUDE.md](CLAUDE.md) is a prompt for an agent that drives ccdrive in plain English.

## Licence

MIT. See [LICENSE](LICENSE).
