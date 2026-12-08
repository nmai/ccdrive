"""The stand-in's composer: replays every byte the fake Claude received and
draws the composer block a real Claude Code 2.1.299 draws, so `ccdrive send`'s
read-back reads something with the real chrome rather than an imitation of
its own parser's expectations.

What it reproduces, each measured on the real TUI:

  * a rule above and below; the first visible row carries the marker, "❯" or
    "!" in shell mode, then a no-break space; every other row is indented two
    spaces; an empty composer shows a DIM placeholder;
  * at most floor(rows / 2) - 5 rows are visible, the last ones, and the
    marker moves to the first visible row;
  * LF inserts, CR submits, Ctrl-U kills back to the start of the line,
    Backspace deletes one character, "!" into an empty composer enters shell
    mode and Backspace on an empty shell-mode composer leaves it, Ctrl-E moves
    to the end of the line, Ctrl-C and escape sequences change nothing here.
    Ctrl-U and Backspace work at the cursor, so text after it survives them.

What it does NOT reproduce is word wrap: rows are cut at the width, mid-word
(by terminal cells, so tmux never wraps one itself). The read-back is
whitespace-blind, so that is the harder case for it, not the easier one. A tab
is drawn as four spaces.

Faults, from the file named by argv[2], space-separated, injected into what is
DRAWN (and therefore into what Enter would submit), never into what arrived:

  displace-once / displace-always   8 characters from the middle moved to the end
  drop-once                         6 characters from a third of the way in gone
  pasted-once                       the middle replaced by a paste placeholder
  noclear                           Ctrl-U and Backspace do nothing
  cursor-short                      after a paste the cursor sits 3 characters
                                    short of the end, as the real one did after
                                    text with zero-width characters in it, so a
                                    clear that does not press Ctrl-E first
                                    leaves those 3 behind
  shell                             the composer starts in shell mode

and one that is not a fault but the newer chrome, measured on 2.1.326:

  chrome-326                        once rows are scrolled out above, the
                                    top rule says so ("─── ↑ 9 more ───…") and
                                    the prompt-mode ❯ is not drawn at all, its
                                    first visible row indented like the rest;
                                    shell mode's ! stays on that row. The top
                                    rule ends with the session's name.

"once" means the first composer generation only: a generation ends when the
text is submitted or deleted down to nothing. Every submission is appended to
<log>.submitted as a JSON line, which is how a test sees what Enter sent.

  argv: <log> <fault file> <width> <height>
"""
import json, sys, unicodedata

log, fault_file, width, height = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
try:
    data = open(log, "rb").read().decode("utf-8", "replace")
except OSError:
    data = ""
try:
    faults = set(open(fault_file).read().split())
except OSError:
    faults = set()


def view(s, gen):
    first = gen == 0
    if ("displace-once" in faults and first) or "displace-always" in faults:
        if len(s) > 12:
            k = min(401, len(s) // 2)
            s = s[:k] + s[k + 8:] + s[k:k + 8]
    if "drop-once" in faults and first and len(s) > 12:
        k = len(s) // 3
        s = s[:k] + s[k + 6:]
    if "pasted-once" in faults and first and len(s) > 60:
        s = s[:len(s) // 4] + "[Pasted text #1 +3 lines]" + s[-20:]
    return s


buf, cur, shell, gen, had, submitted = [], 0, "shell" in faults, 0, False, []
lag = False   # the cursor is short of where it should be (cursor-short)


def line_start(k):
    while k > 0 and buf[k - 1] != "\n":
        k -= 1
    return k


def emptied():
    global gen, had
    if not buf and had:
        gen, had = gen + 1, False


i, n = 0, len(data)
while i < n:
    c = data[i]
    i += 1
    if c in ("\x15", "\x7f", "\x08", "\x05") and lag:
        # The first editing key after a paste finds the cursor short of the end,
        # as the real one was after text with zero-width characters in it.
        cur, lag = max(line_start(len(buf)), len(buf) - 3), False
    if c == "\r":
        submitted.append({"mode": "shell" if shell else "prompt", "text": view("".join(buf), gen)})
        buf, cur, shell, gen, had = [], 0, False, gen + 1, False
    elif c == "\x1b":
        if i < n and data[i] == "[":
            i += 1
            while i < n and not ("@" <= data[i] <= "~"):
                i += 1
            i += 1
        elif i < n and data[i] == "O":
            i += 2
    elif c == "\x05":                       # Ctrl-E: end of the line
        while cur < len(buf) and buf[cur] != "\n":
            cur += 1
    elif c == "\x15":                       # Ctrl-U: kill back to the line's start
        if "noclear" not in faults:
            k = line_start(cur)
            del buf[k:cur]
            cur = k
            emptied()
    elif c in ("\x7f", "\x08"):            # Backspace
        if "noclear" not in faults:
            if cur > 0:
                del buf[cur - 1]
                cur -= 1
                emptied()
            elif not buf and shell:
                shell = False
    elif c == "!" and not buf and not shell:
        shell = True
    elif c in ("\n", "\t") or c >= " ":
        buf.insert(cur, c)
        cur += 1
        had = True
        lag = "cursor-short" in faults

with open(log + ".submitted", "w") as f:
    for s in submitted:
        f.write(json.dumps(s) + "\n")

def cells(c):
    if unicodedata.combining(c):
        return 0
    return 2 if unicodedata.east_asian_width(c) in "WF" else 1


def wrap(line, usable):
    """Rows of at most `usable` terminal cells, so tmux never wraps one itself."""
    out, row, used = [], "", 0
    for c in line:
        w = cells(c)
        if used + w > usable:
            out.append(row)
            row, used = "", 0
        row, used = row + c, used + w
    return out + [row]


content = view("".join(buf), gen)
usable = max(2, width - 2)
rows = []
for line in content.replace("\t", "    ").split("\n"):
    rows += wrap(line, usable)
capacity = max(1, height // 2 - 5)
hidden = max(0, len(rows) - capacity)
rows = rows[-capacity:]
marker = "!" if shell else "❯"
first = marker + " "
if "chrome-326" in faults:
    name = " stand-in ─"
    edge = "─── ↑ %d more " % hidden if hidden else ""
    out = [edge + "─" * (width - len(edge) - len(name)) + name]
    if hidden and not shell:
        first = "  "
else:
    out = ["─" * width]
if content:
    out.append(first + rows[0])
    out += ["  " + r for r in rows[1:]]
else:
    out.append(marker + " " + "\x1b[2m" + 'Try "something"' + "\x1b[0m")
out += ["─" * width, "  stand-in composer"]
sys.stdout.write("\r\n".join(out))
