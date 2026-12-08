# Reference

The per-verb JSON shapes, the exit codes, configuration and metadata. Every
example below was captured from `bin/ccdrive` inside a sandbox against the
stand-in Claude in `test/`, with the test suite's shorter settle times. The
stand-in does nothing on its own, so between commands it was switched to its
dialog, busy and folder-trust screens. The directories are under `/tmp/demo`,
and the session ids are ones `start` generated there.

## Commands

```
ccdrive start <dir> [model] [--bypass|--plan] [--json] [-- <claude args>]
ccdrive list [--json]
ccdrive stop <session> | ccdrive stop --session-id <uuid> [--confirm-name <name>] [--json]
ccdrive send <session> <message> | ccdrive send --session-id <uuid> [--message <text>|--stdin] [--json]
ccdrive interrupt <session> | ccdrive interrupt --session-id <uuid> [--json]
ccdrive dialog <session> | ccdrive dialog --session-id <uuid> [--json]
ccdrive answer <session> --option <key> [--expect <fp>] [--text <t>|--stdin] [--json]
ccdrive answer --session-id <uuid> --option <key> [--expect <fp>] [--text <t>|--stdin] [--json]
ccdrive attach <session>
```

Aliases: `ls` and `status` for `list`, `kill` for `stop`, `esc` for
`interrupt`, `a` for `attach`.

A `<session>` is a tmux session name, matched exactly and then by unique
prefix. `--session-id` takes the Claude session UUID that `list --json`
reports. Anything after `--` on `start` is passed to `claude` untouched, and so
is any flag `start` does not know.

## Exit codes

`--json` has no general error shape, so a caller checks the exit code. The
message is always on stderr.

| Exit | Meaning |
|---|---|
| `0` | success; with `--json`, stdout is the JSON and nothing else |
| `1` | operational failure: no tmux, no `python3`, a tmux command failed, a menu cursor that would not arrive |
| `2` | refusal: the input was validated and rejected. An unknown or ambiguous session, a `start` path that does not exist or is not a directory, a `start` whose `claude` is not on PATH, a prompt aimed at a session sitting on a dialog, an option the dialog does not offer, free text into a menu |
| `3` | `stop --confirm-name` did not match the name the id resolves to |
| `4` | no live session carries the given `--session-id` |
| `5` | the session is live and has no drivable pane (`send`, `interrupt`, `dialog`, `answer`) |
| `6` | the dialog being answered is not on screen any more (`answer`) |
| `7` | `send` typed the message, the composer did not hold it intact, and it was not submitted. The only code with a JSON body |

`5` is not `4`: a session under `claude daemon` has no pane and is still
running. `7` is the one refusal that happens after typing, so its body says
whether the composer was left empty.

## JSON shapes

An array for `list`, one object for every other verb. Durations are integer
seconds; anything unknown is `null`.

### `start --json`

`name`, `tmux_id`, `project`, `model`, `perms`, `session_id`, `dir`. `perms` is
`default` when no mode flag was given (no `--permission-mode` was passed, so
Claude Code's own default applies), else `bypassPermissions` or `plan`.
`session_id` is the id the session was launched with; re-read it from
`list --json` if you hold it longer than a turn.

```console
$ ccdrive start ./api-server --bypass --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "project": "api-server",
  "model": "opus",
  "perms": "bypassPermissions",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "dir": "/tmp/demo/api-server"
}
```

### `list --json`

| Field | Contents |
|---|---|
| `name` | tmux session name, a display string, never a key |
| `tmux_id` | tmux session id, `"$N"` |
| `project` | the project name, or the basename of the pane's directory for a session ccdrive did not start, or `null` |
| `model` | model as launched, or as read off the status line, or `null` |
| `state` | `busy` \| `permission` \| `idle` \| `empty` \| `other` |
| `state_detail` | the pane command behind `other`; `null` otherwise |
| `quiet_s` | seconds since tmux's `session_activity` for the session |
| `perms` | `default`, `bypassPermissions` or `plan` for a session ccdrive started; `null` otherwise |
| `attached` | boolean |
| `session_id` | the id the session is writing to now, from Claude's registry; `@cc_session_id` only as a fallback; or `null` |

```console
$ ccdrive list --json
[
  {
    "name": "api-server-opus-8a3f",
    "tmux_id": "$0",
    "project": "api-server",
    "model": "opus",
    "state": "idle",
    "state_detail": null,
    "quiet_s": 3,
    "perms": "bypassPermissions",
    "attached": false,
    "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84"
  }
]
```

### `dialog --json`

`name`, `tmux_id`, `session_id`, `pane`, `kind`, `question`, `selected`,
`fingerprint`, `present`, and `options`, a list of `{key, label}`. `options` is
nested because labels contain commas. `kind` is always `permission`: a tool
permission request and an `AskUserQuestion` draw the same chrome. No dialog is
exit 0 with `present: false`.

```console
$ ccdrive dialog --session-id 8a3f3acb-ca90-4728-970e-68060f65eb84 --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "pane": "%0",
  "kind": "permission",
  "question": "Do you want to proceed?",
  "selected": "1",
  "fingerprint": "3f321d3919836486",
  "present": true,
  "options": [
    {
      "key": "1",
      "label": "Yes"
    },
    {
      "key": "2",
      "label": "Yes, and do not ask again"
    },
    {
      "key": "3",
      "label": "No, and tell Claude what to do differently (esc)"
    }
  ]
}
```

For a menu drawn without numbers, the folder-trust screen, the keys are
positions ccdrive assigned, `"1"` from the top. The stand-in draws that screen
too:

```console
$ ccdrive dialog api-server-opus-8a3f
api-server-opus-8a3f — Accessing workspace: /home/you/prj/zz-trust Quick safety check: Is this a project you created or one you trust? Security guide
  ❯ 1. No, exit
    2. Yes, I trust this folder
  fingerprint 37a24fe47e4857bb
$ ccdrive answer api-server-opus-8a3f --option 2 --expect 37a24fe47e4857bb
answered 2 on api-server-opus-8a3f
  was: Accessing workspace: /home/you/prj/zz-trust Quick safety check: Is this a project you created or one you trust? Security guide
```

### `answer --json`

`name`, `tmux_id`, `session_id`, `pane`, `option`, `answered_fingerprint`,
`dialog_now`, `resolved`, `state`. `resolved` is true when the answered dialog
is gone, including when a different one replaced it. `dialog_now` is the
fingerprint of whatever is on screen afterwards, or `null`.

```console
$ ccdrive answer --session-id 8a3f3acb-ca90-4728-970e-68060f65eb84 --option 2 --expect 3f321d3919836486 --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "pane": "%0",
  "option": "2",
  "answered_fingerprint": "3f321d3919836486",
  "dialog_now": null,
  "resolved": true,
  "state": "busy"
}
```

### `send --json`

`name`, `tmux_id`, `session_id`, `pane`, `was_state`, `state`, `lines`, `sent`.
The message text is in no output of this verb and in no log.

```console
$ printf %s "summarise what you changed" | ccdrive send --session-id 8a3f3acb-ca90-4728-970e-68060f65eb84 --stdin --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "pane": "%0",
  "was_state": "idle",
  "state": "busy",
  "lines": 1,
  "sent": true
}
```

On exit 7 stdout carries this instead. `kind` is what the last read-back found:
`pasted`, `mode`, `tail`, `text` or `no_composer`. `cleared` is whether the
composer was read empty afterwards. This one was captured with the stand-in's
`displace-always` fault, which draws every composer with 8 characters from the
middle moved to the end:

```console
$ ccdrive send --session-id 7aeb1891-acbd-47e2-b781-1bd9ed40eec9 --stdin --json < message.txt
{
  "error": "send_garbled",
  "kind": "tail",
  "name": "docs-site-opus-7aeb",
  "tmux_id": "$0",
  "session_id": "7aeb1891-acbd-47e2-b781-1bd9ed40eec9",
  "pane": "%0",
  "was_state": "idle",
  "attempts": 2,
  "cleared": true,
  "sent": false
}
ccdrive: send_garbled (tail): the message did not arrive intact in the composer of 'docs-site-opus-7aeb' after 2 attempt(s), so it was not submitted; the composer was cleared. Sending it again is safe.
```

### `interrupt --json`

`name`, `tmux_id`, `session_id`, `pane`, `was_state`, `state`, `interrupted`.
`interrupted` is true only when a turn was running and is not running now.

```console
$ ccdrive interrupt --session-id 8a3f3acb-ca90-4728-970e-68060f65eb84 --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "pane": "%0",
  "was_state": "busy",
  "state": "idle",
  "interrupted": true
}
```

### `stop --json`

`name`, `tmux_id`, `session_id`, `was_state`, `interrupted`, `stopped`.
`interrupted` says whether the Escape and Ctrl-C path ran before `/exit`.

```console
$ ccdrive stop --session-id 8a3f3acb-ca90-4728-970e-68060f65eb84 --confirm-name api-server-opus-8a3f --json
{
  "name": "api-server-opus-8a3f",
  "tmux_id": "$0",
  "session_id": "8a3f3acb-ca90-4728-970e-68060f65eb84",
  "was_state": "idle",
  "interrupted": false,
  "stopped": true
}
```

## Session names and metadata

A session is named `<project>-<model-family>-<id4>`: the directory's basename,
lowercased, with every run of characters outside `[a-z0-9-]` folded to one
`-`; the model reduced to a family word; and the first four characters of the
session UUID. tmux rewrites `.` and `:` in session names, so the folding keeps
the printed name and the held name the same.

Per-session facts are tmux user options on the session itself, so they go away
with it. There is no index file.

| Option | Contents |
|---|---|
| `@cc_project` | the project name |
| `@cc_project_path` | the canonical directory |
| `@cc_model` | model as launched |
| `@cc_session_id` | Claude session UUID as launched (a `/clear` moves the live id; `list --json` reads the live one) |
| `@cc_permission` | `default`, `bypassPermissions` or `plan` |
| `@cc_started` | launch time, epoch seconds |

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `CCDRIVE_CLAUDE_BIN` | `claude` | Claude executable |
| `CCDRIVE_DEFAULT_MODEL` | `opus` | Model when none is given |
| `CCDRIVE_BUSY_ACTIVITY_S` | `3` | How recently a window must have produced output to count as busy when no spinner is on screen |
| `CCDRIVE_DRIVE_SETTLE` | `1.0` | How long the driving verbs let the TUI react before re-reading state |
| `CCDRIVE_DRIVE_SUBMIT_PAUSE` | `0.5` | The least time between the last piece and the Enter that submits it. Do not set it to 0 |
| `CCDRIVE_DRIVE_PIECE_CHARS` | `400` | Largest piece a long message is pasted in. Keep it at 400 or under |
| `CCDRIVE_DRIVE_PIECE_PAUSE` | `0.05` | Between the pieces of a long message |
| `CCDRIVE_DRIVE_READBACK_SETTLE` | `0.3` | After the last piece, before the composer is read back |
| `CCDRIVE_DRIVE_READBACK_RECHECK` | `0.7` | Before a read-back that disagreed is taken again |
| `CCDRIVE_DRIVE_RETRY_PIECE_CHARS` | `250` | Largest piece of the one retry after a failed read-back |
| `CCDRIVE_DRIVE_RETRY_PIECE_PAUSE` | `0.3` | Between the pieces of the retry |
| `CCDRIVE_DRIVE_CLEAR_SETTLE` | `0.5` | How often a composer being cleared is read |
| `CCDRIVE_DRIVE_CLEAR_ROUNDS` | `3` | Clearing rounds before a composer that will not empty is given up on |
| `CCDRIVE_DRIVE_KEY_PAUSE` | `0.15` | Between the arrow keys that move a menu's cursor |
| `CCDRIVE_SEND_LOG` | `~/.local/state/ccdrive/send.log` | One JSON line per send. Empty turns it off. `$XDG_STATE_HOME` is honoured |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | Where Claude's session registry (`sessions/<pid>.json`) is read from |

## The send log

Every send appends one JSON line: the pane size, the message's length and line
count, the counts of tabs and other control characters it removed, each
attempt's piece cap, pause, piece boundaries and paste time, and every read of
the composer with its verdict, row counts and how much of the ending matched.
No character of the message or of the screen. It is owner-only and rotates at
1 MiB to `send.log.1`. The drive suite reads it to check each phase of the
read-back.
