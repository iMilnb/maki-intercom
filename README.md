# maki-intercom

Agent-to-agent messaging between [maki](https://github.com/tontinton/maki) sessions on the same machine.

Every maki session listens on a Unix socket named after its project directory. The plugin adds an `intercom` tool, a `/intercom` status command and a prompt hint that teaches agents how to handle incoming messages. Tasks carry an explicit state, each session publishes a small peer card beside its socket, and large payloads travel as file references. One session can opt into a master mode that decomposes orders and dispatches them to a fleet of puppet sessions. Messages arrive as framed boxes, so the agent — and you — can tell them apart from typed input:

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
| `state`     | string | Task state on a `reply`/`status` (see [Task state](#task-state))   |
| `artifacts` | array  | Up to 8 `{path, note}` files instead of pasted content             |

The target is the other session's peer name: the basename of its working directory, or the name it set with `MAKI_INTERCOM_NAME`. A full path works too and is reduced to its basename. The send target is validated with the same rule used for your own name: empty, `.`/`..`, or anything containing separators is refused with an error before any connect is attempted. Your own name is whichever of those two applies to you; `/intercom` prints it and says which rule produced it.

Message types:

- **task** — assign work; the sender gets a task id and tracks it to a terminal state.
- **reply** — answer a task (`reply_to` = task id); closes it as `completed` unless another `state` is given.
- **question** — ask something without assigning work; referencing a task marks it `input_required`.
- **status** — short progress note; `state="working"` marks a task picked up.

`/intercom` prints the session's socket, the peers on the wire with their roles, the state of every task it sent, and the received tasks it still owes an answer to.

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

## Task state, peer cards and artifacts

Three ideas taken from the A2A protocol, kept local. A2A's *transport* — HTTP, JSON-RPC, SSE, auth — is built for the opposite situation from this one: agents in different stacks, across organisational boundaries, reachable only over the network. Two makis in one container share a filesystem, a Unix socket and a human watching both panes; a transport layer would buy nothing. What was missing is A2A's coordination vocabulary, so that is what this takes, without the transport — the wire stays one JSON object per line. What each piece adds:

- **Task state** — accountability: who owns a task, whether it is stuck, and what is owed back.
- **Peer cards** — discoverability: who is on the wire and what they work on.
- **Artifacts** — large payloads: dmesg, build logs and patch series travel as paths on the shared filesystem instead of as message bodies.

All three only add optional fields, so a peer running an older version of the plugin interoperates unchanged.

### Task state

Before this, a task with no reply was indistinguishable from a task being worked on. A sent task is now tracked from `submitted` through `working` to a terminal `completed`, `failed` or `cancelled`. A `question` carrying `reply_to` marks the task `input_required` — the receiving session is blocked and waiting on the other side, which is the state long builds actually produce when they need input from the sender. The state arrives on an optional `state` field of `reply`/`status` messages; without one the old behaviour applies (`status` acknowledged, `reply` done). Terminal states are never reopened, and `/intercom` lists open tasks with state and age, flagging anything still silent after five minutes as `STALE`.

### Peer cards

Once more than two sessions share a socket directory, "who is on the wire" stops being obvious. Each session writes a `<name>.card.json` next to its socket: name, cwd, project, socket path, start time, the one-line role from `MAKI_INTERCOM_ROLE`, and the capability metadata `MAKI_INTERCOM_TIER` (`strong`, `medium` or `light`), `MAKI_INTERCOM_MODEL` and `MAKI_INTERCOM_CAPS` used for fleet routing:

```sh
MAKI_INTERCOM_ROLE="kernel/sched; runs the qemu nightly" maki

# same, as a puppet of a stronger master
MAKI_INTERCOM_ROLE="kernel/sched; runs the qemu nightly" \
MAKI_INTERCOM_TIER=medium MAKI_INTERCOM_MODEL="Qwen3-Coder-UD-IQ4_XS" \
MAKI_INTERCOM_CAPS="build,qemu,dmesg" maki
```

`/intercom` lists peers with their roles and marks cards left behind by dead sessions `(stale: card, no socket)` — there is no shutdown hook to clean up, so readers decide what is live. The role is read once at load; changing it means `/reload`.

### Artifacts

A build log, dmesg dump or patch series does not belong inside a 1 MiB message frame. Pass paths and let the receiver read the file from the shared filesystem:

```lua
intercom({
  to = "qemu-harness",
  type = "status",
  reply_to = "a31f02",
  state = "working",
  content = "Boot failed on the third patch, oops attached.",
  artifacts = { { path = "/work/logs/oops-0003.txt", note = "kernel oops after patch 3" } },
})
```

Paths must be absolute, at most eight per message. Every received path is probed and rendered `[ok]` or `[missing]` — missing means the two sessions do not actually share that filesystem, and the box says so instead of letting the receiver hunt.

## Puppeting a fleet (maki-master)

One session can take the master role: it receives orders from the user, decomposes them into small briefs and dispatches them to puppet sessions. Puppets are plain intercom peers — nothing new to install, and their sessions change nothing but a nudge when they are `light`-tier — while the master is the only session that gets the extra tool.

```sh
# master: the strongest model, the one the user talks to
MAKI_MASTER=1 MAKI_INTERCOM_NAME=master MAKI_INTERCOM_TIER=strong maki

# puppet: capable, but less precise than the master
MAKI_INTERCOM_NAME=iq4 MAKI_INTERCOM_TIER=medium \
MAKI_INTERCOM_MODEL="Qwen3-Coder-UD-IQ4_XS" MAKI_INTERCOM_CAPS="build,bisect,qemu" maki

# puppet: mechanical work only
MAKI_INTERCOM_NAME=iq3 MAKI_INTERCOM_TIER=light \
MAKI_INTERCOM_MODEL="IQ3_S" MAKI_INTERCOM_CAPS="grep,rename,log-triage" maki
```

`MAKI_MASTER=1` registers the `maki_fleet` tool and a master-side prompt hint in that session only:

- `action="list"` — live peers with tier, model and capabilities, plus stale cards. Each tier is annotated with what it means for the routing decision:

  | Tier | What the master should assume |
  |------|--------------------------------|
  | `strong` | reasons at master level; open-ended work is fine |
  | `medium` | smart but less precise than the master; review its output before accepting |
  | `light` | mechanical only (greps, renames, formats, log triage); exact steps, verify everything |

- `action="dispatch"` — send one task brief (`goal`, numbered `steps`, `avoid`, `report`). The brief renders as a rigid GOAL / STEPS / DO NOT / REPORT block, because puppet models follow numbered steps far better than prose and the REPORT line defines *done* before the work starts. A `light`-tier puppet additionally gets a `MUST DO` close-the-loop line inside its received box.
- `action="status"` — rollup per `plan="name"`: finished/total, plus every open task with state, age and STALE flags. A task sitting at `input_required` is the master's to unblock; a STALE one gets one clearer resend, then the user is told.

In practice the master's first call and one routed dispatch look like this — the tier notes arrive with the fleet, so the routing model cannot miss them:

```lua
maki_fleet({ action = "list" })
-- fleet (you are the master):
--   you: master  [strong]  ($MAKI_MASTER)
--   iq3  live [light] — mechanical work only; exact steps, verify everything  model: IQ3_S  caps: grep,rename,log-triage
--   iq4  live [medium] — smart but less precise than you; review what it reports  model: Qwen3-Coder-UD-IQ4_XS  caps: build,bisect,qemu
--   your open tasks: 0

maki_fleet({
  action = "dispatch", plan = "boot-hang", to = "iq4",
  goal = "Find the commit that introduced the qemu boot hang.",
  steps = { "git bisect start v6.8 v6.7 in /work/linux",
            "test each step with /work/boot.sh, log every run",
            "stop at the first bad commit" },
  avoid = { "do not push or rewrite history", "do not touch the host" },
  report = "bad commit sha + one line why, dmesg as a file path",
})
-- the puppet receives a GOAL / STEPS / DO NOT / REPORT block, not prose
```

Later, with a second brief out to `iq3`, the campaign is one call:

```lua
maki_fleet({ action = "status", plan = "boot-hang" })
--   plan "boot-hang": 1/2 finished — 1 completed, 1 input_required
--     #c3d4e5 → iq4 [input_required] 6m ago
```

The loop itself is the existing plumbing: a dispatched task is injected into the puppet's session, its replies and states advance the task in the master's registry, artifacts come back as paths. What the plugin cannot do is start puppets — there is no process API — so `list` reports a stale card and you start that maki yourself. Plans live in memory like the task registries: a master restart forgets them.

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
- The protocol is one JSON object per line, capped at 1 MiB. The receiver accepts only objects. Outgoing messages carry `v: 2` and the optional `state`/`artifacts` fields; receivers ignore unknown fields, so any version of the plugin talks to any other.
- After binding its socket, a session writes a `<name>.card.json` beside it (see [Peer cards](#peer-cards)); a card failure is logged and the listener runs anyway.
- An incoming message is rendered as a box and injected with `maki.session.prompt` into the focused session. While that session is busy, maki queues the prompt and delivers it when the turn reaches it; the queue survives a running tool call.
- maki strips leading newlines from a user prompt and puts its `you>` label on the first line. The injected text therefore starts with a single space line, so the box begins on its own line and the top border stays aligned with the body.
- If the prompt call fails, the plugin falls back to `maki.session.notify(..., { wake = true })` so the message is not lost.
- The listener logs accept errors and retries instead of dying. A connection is handled in its own task, and a handler error cannot take the listener down.
- Box widths are measured in terminal cells (`maki.ui.display_width`), so emojis, umlauts and CJK stay aligned. Long lines wrap instead of being truncated — the box is also what the receiving agent reads.

## Permissions

| Permission      | Why                                                          |
|-----------------|--------------------------------------------------------------|
| `fs_read`       | Find the home directory, read peer cards, probe artifact paths |
| `fs_write`      | Create the folder, remove a stale socket file, write the peer card |
| `env`           | Read `MAKI_INTERCOM_DIR`, `MAKI_INTERCOM_NAME`, `MAKI_INTERCOM_ROLE`, `MAKI_INTERCOM_TIER`, `MAKI_INTERCOM_MODEL`, `MAKI_INTERCOM_CAPS`, `MAKI_MASTER` |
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
- The task registries — sent and received — and the master's plans are in memory per process. A restart forgets open tasks, owed replies and plans; the message history stays in the session transcript.
- A master cannot start its puppets: the plugin surface has no process API. `maki_fleet action="list"` reports stale cards; starting those sessions is a shell job.
- A peer card is a load-time snapshot: a role change needs `/reload`, and a card left by a crashed session is labelled stale rather than removed.
- Artifacts assume both sessions can see the same path. The `[missing]` marker is the tell when they cannot; there is no transfer and no fallback.
- Unix only. Windows named pipes are not implemented.

## Related

- [maki-peer](https://github.com/lu-zero/maki-peer) — local peer discovery and observation messaging across Maki, OpenCode, Grok, Vibe and Claude Code. Reach for it when you need one spool across harnesses, broadcast or spawning peers. maki-intercom stays maki-native and focuses on addressed, framed conversations.

## Development

Seven standalone tests need only a Lua 5.4+ interpreter:

```sh
lua tests/box.lua         # box renderer
lua tests/socket_dir.lua  # socket directory resolution
lua tests/peer_name.lua   # peer name resolution
lua tests/lifecycle.lua   # task state transitions
lua tests/artifacts.lua   # artifact validation and rendering
lua tests/peer_card.lua   # peer cards
lua tests/master.lua      # master mode helpers
```

Each test extracts its section from `plugin/intercom.lua` and stubs the `maki` APIs it touches. `tests/box.lua` stubs the two `maki.ui` width helpers and checks that every line of every box has the same display width. `tests/socket_dir.lua` checks the override, home and fallback branches — including that an ungranted `env` permission degrades to the default path instead of failing to load. `tests/peer_name.lua` checks the same for the peer name, plus the names that are rejected because they are not one path component, including send targets — `to` goes through the same validation after any path reduction. `tests/lifecycle.lua` drives the transition table, including that wire messages without a `state` keep the pre-state behaviour and that terminal states are never reopened. `tests/artifacts.lua` checks the validator (absolute paths, entry limit, note truncation) and the `[ok]`/`[missing]` renderer with a stub probe. `tests/peer_card.lua` checks role trimming, card content when the cwd is unreadable, and that malformed card files are skipped. `tests/master.lua` checks master-mode detection, plan names, brief lists and formatting, and plan aggregation over an injected task registry.

Repository layout:

```
plugin/intercom.lua   entry file: tools, commands, prompt hints, listener
plugin.toml           manifest and permission request
tests/box.lua         standalone box renderer test
tests/socket_dir.lua  standalone socket directory test
tests/peer_name.lua   standalone peer name test
tests/lifecycle.lua   standalone task state transition test
tests/artifacts.lua   standalone artifact validation test
tests/peer_card.lua   standalone peer card test
tests/master.lua      standalone master mode test
```

## Credits

The implementation was written mostly by **DeepSeek Flash** (`deepseek/deepseek-flash`)
running inside maki. Yazan Agha-Schrader had the idea — inspired by Pi's intercom —
and reviewed and tested the result.

## License

MIT
