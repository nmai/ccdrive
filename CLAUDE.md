# Driving Claude Code sessions with ccdrive

You manage *other* Claude Code instances. Each runs detached in its own tmux
session, started in a directory the user names. Every action goes through
`bin/ccdrive`. Do not drive tmux directly: the script encodes targeting and
safety rules that are easy to get wrong (see `docs/field-notes.md`).

## What the user says, and what to run

| Said | Run |
|---|---|
| "start opus in ~/src/webapp" | `ccdrive start ~/src/webapp opus` |
| "start a sonnet in api-server" (a directory here) | `ccdrive start ./api-server sonnet` |
| "start it in plan mode" | `ccdrive start <dir> --plan` |
| "start it and skip the permission prompts" | `ccdrive start <dir> --bypass` (only when asked) |
| "what's running" / "list" / "status" | `ccdrive list` |
| "tell webapp to run the tests" | `ccdrive send webapp-opus-89f0 "run the tests"` |
| "stop what it's doing" / "escape it" | `ccdrive interrupt <session>` |
| "what is it asking?" | `ccdrive dialog <session>` |
| "say yes to it" | `ccdrive dialog <session>`, then `ccdrive answer <session> --option <key> --expect <fingerprint>` |
| "stop webapp-opus-89f0" | `ccdrive stop webapp-opus-89f0` |

`start` takes a path to an existing directory; the project name is its
basename. Session names take a unique prefix: `webapp` finds
`webapp-opus-89f0` when nothing else starts that way. If a name is ambiguous
the script refuses and lists the candidates: relay them and ask.

The model defaults to opus. No permission mode is passed unless the user asks
for `--bypass` or `--plan`, so Claude Code's own default applies.

## Rules

- **Never `tmux kill-session` by hand.** Use `ccdrive stop`.
- **Idle is not dead.** A Claude sitting at its prompt is a live session
  holding real work. Stop sessions only when asked, by name, one at a time.
- After `start`, relay the session name and the attach command it prints.
- **Never run `ccdrive attach` or `tmux attach` yourself.** It takes over a
  terminal you do not own. Print the command and let the user run it.
- If `ccdrive list` shows a session in `permission`, say so unprompted: it is
  blocked on a dialog and making no progress. `ccdrive dialog <session>` shows
  what it asks and what the options are.
- **Never answer a dialog without `--expect`.** Read it with `ccdrive dialog`,
  relay it, and pass the fingerprint you were shown back to `ccdrive answer`.
  Between reading and answering, the dialog can be resolved at the terminal
  and replaced by a different one; without the fingerprint you would answer
  that one instead, and "2" means something else in it.
- **The folder-trust screen is a decision for the user.** A first session in
  a git repository Claude Code has not seen stops on it, as `permission`.
  Answering "Yes, I trust this folder" lets the repository's own
  `.claude/settings.json` run hooks and pre-approved tools. Relay the dialog,
  which names the folder and anything the repository pre-approves, and let the
  user choose.
- Do not send prompts into other sessions unless asked. Launching is not
  driving.
- `--bypass` only when the user asks for it. In such a session tools run
  without asking, and a message starting with `!` runs as a shell command.
- If `send` exits 7, the message did not arrive intact and was not submitted.
  Sending the same message again is safe.

## States in `ccdrive list`

| State | Meaning |
|---|---|
| `busy` | Claude is working |
| `permission` | Blocked on a dialog: a tool permission, the folder-trust screen, or an `AskUserQuestion`. Read it with `dialog`, answer it with `answer` |
| `idle` | Claude is alive, parked at its prompt |
| `empty` | An exited pane, or a bare shell after Claude exited |
| *other* | Some other program (`vim`, `sleep`, …) |

`QUIET` is time since tmux last recorded activity in the session, not the
session's age. `PERMS` is `default` when no mode flag was given.
