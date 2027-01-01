# supervise Claude Code on another computer

[claude.py](claude.py) serves the Claude Code of a computer as files, at
a Unix socket. It is one file. It needs Python 3.9 or later and Claude
Code, and no package, no cosmic and no network port. You forward the
socket by ssh to the computer that runs your cosmic machine, and have
each conversation there as a folder.

## start it

On the computer with Claude Code, here `devbox`:

```text
nohup python3 claude.py > claude.log 2>&1 &
```

It listens at `~/.local/state/cosmic/srv/claude.sock`, and keeps the
conversations in `~/.local/state/cosmic/agent/claude.db`. SIGTERM ends
it. A conversation works in the folder where you started `claude.py`,
until you set its `dir`. `claude` must be in the `PATH` there: without
it each text fails, and the answer says so.

On your laptop:

```text
mkdir -p ~/.local/state/cosmic/srv
ssh -N -o StreamLocalBindUnlink=yes -o ExitOnForwardFailure=yes \
  -o ServerAliveInterval=15 \
  -L ~/.local/state/cosmic/srv/devbox.sock:/home/ann/.local/state/cosmic/srv/claude.sock devbox
```

- The path on `devbox` must be a whole one. `claude.py` prints the
  command with it.
- `StreamLocalBindUnlink` replaces the socket that an earlier ssh left.
- If ssh ends, the conversations go on. Start ssh again, and the next
  use of a file connects again.
- The name `devbox.sock` gives the files their place, `/n/devbox`. Use
  another name for each computer.

Who can connect to the socket can have Claude Code run programs on
`devbox` with your rights. The folder `srv` is open to you alone.

## use it

`cosmic machine` has each socket of that folder at `/n`. In `cosmic sh`,
run `mount ~/.local/state/cosmic/srv/devbox.sock /n/devbox` first.

```text
cd /n/devbox
{ read _ id; echo dir /home/ann/project >&0; } <> new/ctl
echo 'Why does the build fail?' > $id/cons
cat $id/cons                 # the answer, as it comes
cat */status                 # what each conversation does
cat confirm                  # the calls that wait for a yes; then it waits for more
echo allow $id CALL > confirm
echo stop > $id/ctl
```

Each conversation has a Claude Code of its own, so as many work at the
same time as you start. `README` in that folder says what each file is.

[`cosmic.agent.files`] can hold these conversations too, beside those
with other agents: its model `devbox/opus` is the model `opus` of the
service `devbox`. There, `tools machine` gives Claude Code the tools of
your laptop's machine in place of its own, which work on `devbox`.

A page of `cosmic machine --page` has the sockets and services that you
name: [page.md](page.md).

## with cosmic on that computer

[`cosmic.agent.claude_service`] is the same service in cosmic. Both have
the same files, the same socket and the same database, so one can go on
with the conversations of the other. The same tests run against both.
Only one of them can run at a time.

The one in Python is simpler in two ways:

- It speaks 9P2000.L and no plain 9P2000.
- It does not make an image smaller. One of more than 3.75 MiB ends the
  answer with an error, and the API refuses one with a side of more than
  8,000 pixels.

[`cosmic.agent.claude_service`]: ../../cosmic/agent/claude_service.tl
[`cosmic.agent.files`]: ../../cosmic/agent/files.tl
