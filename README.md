# maki-intercom

Agent-to-agent messaging between [maki](https://github.com/tontinton/maki) sessions on the same machine.

Every maki session listens on a Unix socket named after its project directory. The plugin adds an `intercom` tool, a `/intercom` status command and a prompt hint that teaches agents how to handle incoming messages. Messages arrive as framed boxes, so the agent — and you — can tell them apart from typed input:

```
┌─ 📥 ← agent-gateway ──────────────────────────────────────┐
│ [task #a31f02]                                            │
│ Please run the migration and report the row count.        │
└───────────────────────────────────────────────────────────┘
```

## Demo

[![maki-intercom demo](demo.gif)](https://asciinema.org/a/1275031)

Two `maki-fork` sessions in separate directories take a task each — a read-only audit over ssh and
a web research question — and report back with `type=status` and `type=reply`. Every message shows
up as a framed box in the sender's and the receiver's pane. The [recording](https://asciinema.org/a/1275031)
is two minutes; the GIF above is cut from it.

## Requirements

- maki 0.7.4 or newer
- Linux or macOS (Unix domain sockets)

## Install

Either add the package to `~/.config/maki/init.lua`:

```lua
maki.pack.add({
  "https://github.com/mounta11n/maki-intercom",
})
```

or install the files yourself — maki only `require`s from `lua/` under its config dir, so a checkout elsewhere is not reachable:

```sh
mkdir -p ~/.config/maki/lua
cp plugin/intercom.lua ~/.config/maki/lua/intercom.lua
```

Then load it from `~/.config/maki/init.lua`:

```lua
require("intercom")
```

Grant the permissions in `~/.config/maki/plugin.toml` (merge into an existing file — this one is your own, so unlisted keys default to granted, but say what you use):

```toml
min_maki_version = "0.7.4"

[permissions]
fs_read = true
fs_write = true
env = true
run = true
agent = true
session_write = true
```

Keep the `min_maki_version` line. A local install does not inherit the manifest's floor, so without it an maki older than 0.7.4 still loads the file and then dies inside the background listener — the Unix socket API is missing — with nothing better than `plugin global/init.lua: spawned task failed`. With the floor set, maki skips the file and warns at startup instead.

Restart maki, or run `/reload`, and approve the permissions it asks for. A symlink works too (`ln -s .../maki-intercom/plugin/intercom.lua ~/.config/maki/lua/intercom.lua`), which keeps a `git pull` live.

## Usage

The `intercom` tool takes four fields:

| Field       | Type   | Description                                                        |
|-------------|--------|--------------------------------------------------------------------|
| `to`        | string | Target peer name, e.g. `agent-gateway`                             |
| `content`   | string | Message body; markdown is fine                                     |
| `type`      | string | `task` (default), `reply`, `question` or `status`                  |
| `reply_to`  | string | Task id for a `reply` or `status`                                  |

The target is the other session's peer name: the basename of its working directory, or the name it set with `MAKI_INTERCOM_NAME`. A full path works too and is reduced to its basename. Your own name is whichever of those two applies to you; `/intercom` prints it and says which rule produced it.

Message types:

- **task** — assign work; the sender gets a task id and can track the answer.
- **reply** — answer a task and close it (`reply_to` = task id).
- **question** — ask something without assigning work.
- **status** — short progress note, also closes the task as acknowledged.

`/intercom` prints the session's socket, the peers that currently have a socket and the open tasks it sent.

### Example

Session `agent-gateway` asks session `companion`:

```lua
intercom({
  to = "companion",
  type = "task",
  content = "Run the test suite and send me the failing test names.",
})
```

The companion sees a boxed task and replies:

```lua
intercom({
  to = "agent-gateway",
  type = "reply",
  reply_to = "a31f02",
  content = "Two failures: test_login_refresh, test_retry_budget.",
})
```

## Sharing one socket directory across containers

Sessions in separate containers can still reach each other: a Unix socket is an ordinary file, so sharing its directory is enough and nothing else about the containers has to be shared. Point every container at one mounted directory:

```yaml
services:
  maki-a: &maki
    image: my-maki
    user: "1000:1000"
    volumes:
      - intercom:/run/intercom
    environment: &env
      MAKI_INTERCOM_DIR: /run/intercom
      MAKI_INTERCOM_NAME: orchestrator
  maki-b:
    <<: *maki
    environment:
      <<: *env
      MAKI_INTERCOM_NAME: worker
```

Four things to get right:

- **`MAKI_INTERCOM_DIR`** moves the socket folder. It is expanded with `maki.fs.abspath`, so `~/shared/intercom` works and a relative value resolves against the session's directory — pass an absolute path inside the mount. Reading it costs the `env` permission; without that grant the plugin loads and quietly uses the default path, so check the `(source)` suffix in the log line or in `/intercom` to see which rule won.
- **Same UID.** `bind()` creates the socket `0777 & ~umask`, so `connect()` fails for a different UID even though the file is visible. Run the containers with `--user $(id -u):$(id -g)`, or a shared group with a `0002` umask.
- **Distinct names.** A socket is named after the session's directory basename, so `/work` in every container means every session binds `work.sock` and the last one to load wins. `MAKI_INTERCOM_NAME` overrides it, which is what the example above does; the value must be one non-empty path component, and anything else — empty, `..`, a separator — is warned about and ignored in favour of the directory basename.
- **Local filesystem only.** A bind mount, named volume or tmpfs on the host is fine; NFS is unreliable for sockets, and no shared filesystem crosses machines.

A stale `*.sock` left by a container that exited is removed when a session with that name binds again, but `/intercom` lists it until then — delete it by hand after a container is gone for good.

## How it works

- Each session binds `<socket-dir>/<name>.sock` at plugin load. The name is `$MAKI_INTERCOM_NAME` when set, otherwise the basename of the working directory. The directory is `$MAKI_INTERCOM_DIR` when set, otherwise `~/.local/state/maki/intercom`, and `/tmp/maki-intercom` when no home directory is available. `/intercom` and the startup log name the rule that won for both.
- A socket path longer than 100 bytes is warned about: `struct sockaddr_un` holds about 107 on Linux and 103 on macOS, which deep mount paths can exceed.
- The protocol is one JSON object per line, capped at 1 MiB. The receiver accepts only objects.
- An incoming message is rendered as a box and injected with `maki.session.prompt` into the focused session. While that session is busy, maki queues the prompt and delivers it when the turn reaches it; the queue survives a running tool call.
- maki strips leading newlines from a user prompt and puts its `you>` label on the first line. The injected text therefore starts with a single space line, so the box begins on its own line and the top border stays aligned with the body.
- If the prompt call fails, the plugin falls back to `maki.session.notify(..., { wake = true })` so the message is not lost.
- The listener logs accept errors and retries instead of dying. A connection is handled in its own task, and a handler error cannot take the listener down.
- Box widths are measured in terminal cells (`maki.ui.display_width`), so emojis, umlauts and CJK stay aligned. Long lines wrap instead of being truncated — the box is also what the receiving agent reads.

## Permissions

| Permission      | Why                                                          |
|-----------------|--------------------------------------------------------------|
| `fs_read`       | Find the home directory for the socket folder                |
| `fs_write`      | Create the folder and remove a stale socket file             |
| `env`           | Read `MAKI_INTERCOM_DIR` and `MAKI_INTERCOM_NAME`              |
| `run`           | Bind and connect Unix sockets (`maki.net`)                   |
| `agent`         | Start a turn in the receiving session                         |
| `session_write` | Inject the message as a prompt                                |

No network permission is requested. The plugin never opens a TCP connection.

## Security

Without the override the sockets live in a directory under your home, so another local user can neither pre-create the directory nor replace a socket. Only processes running as you can connect, and that is the trust boundary: treat incoming messages like any other prompt from another agent, not like a signed instruction.

That guarantee depends on the directory. `/tmp/maki-intercom`, used when no home directory is available, is world-writable: any local user can create the directory, replace a socket and read what arrives, so treat messages there as coming from anyone on the machine.

`MAKI_INTERCOM_DIR` widens that boundary to whatever the directory you point at allows, which is why the containers recipe keeps every container on one UID. Nothing in the protocol authenticates the sender.

The protocol has no authentication or encryption. It is a local IPC convenience, not a transport for untrusted hosts.

## Limitations

- Two sessions whose names collide share one socket: the second to load removes the first's socket file and binds over it, so messages meant for the first go to the second. Directory basenames collide easily — two checkouts both called `api`, or two containers both starting in `/work` — so set `MAKI_INTERCOM_NAME` on one of them. A reload of the same session is fine: it removes its own stale socket first.
- The task registry is in memory per process. A restart forgets sent tasks; the message history stays in the session transcript.
- Unix only. Windows named pipes are not implemented.

## Related

- [maki-peer](https://github.com/lu-zero/maki-peer) — local peer discovery and observation messaging across Maki, OpenCode, Grok, Vibe and Claude Code. Reach for it when you need one spool across harnesses, broadcast or spawning peers. maki-intercom stays maki-native and focuses on addressed, framed conversations.

## Development

Three standalone tests need only a Lua 5.4+ interpreter:

```sh
lua tests/box.lua         # box renderer
lua tests/socket_dir.lua  # socket directory resolution
lua tests/peer_name.lua   # peer name resolution
```

Each test extracts its section from `plugin/intercom.lua` and stubs the `maki` APIs it touches. `tests/box.lua` stubs the two `maki.ui` width helpers and checks that every line of every box has the same display width. `tests/socket_dir.lua` checks the override, home and fallback branches — including that an ungranted `env` permission degrades to the default path instead of failing to load. `tests/peer_name.lua` checks the same for the peer name, plus the names that are rejected because they are not one path component.

Repository layout:

```
plugin/intercom.lua   entry file: tool, command, prompt hint, listener
plugin.toml           manifest and permission request
tests/box.lua         standalone box renderer test
tests/socket_dir.lua  standalone socket directory test
tests/peer_name.lua   standalone peer name test
```

## Credits

The implementation was written mostly by **DeepSeek Flash** (`deepseek/deepseek-flash`)
running inside maki. Yazan Agha-Schrader had the idea — inspired by Pi's intercom —
and reviewed and tested the result.

## License

MIT
