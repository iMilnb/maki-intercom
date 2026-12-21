# maki-peons

Agent-to-agent messaging and fleet orchestration between [maki](https://github.com/tontinton/maki) sessions on the same machine. A fork of [maki-intercom](https://github.com/mounta11n/maki-intercom), maintained independently because upstream does not engage with patches — everything documented on this page lives on this repository's `master`.

Every maki session binds a Unix socket named after its session id and announces itself in a shared peer registry: id, current title — what `/rename` sets — project, model, role. Peers are addressed by title or by id, and a heartbeat marks dead sessions out of the list. The plugin adds an `intercom` tool, a `/intercom` status command and a prompt hint that teaches agents how to handle incoming messages. Tasks carry an explicit state and large payloads travel as file references. One session can opt into a master mode that decomposes orders and dispatches them to a fleet of puppet sessions. Messages arrive as framed boxes, so the agent — and you — can tell them apart from typed input:

```
┌─ 📥 ← agent-gateway ──────────────────────────────────────┐
│ [task #a31f02]                                            │
│ Please run the migration and report the row count.        │
└───────────────────────────────────────────────────────────┘
```

## Demo

[![maki-peons demo](demo.gif)](https://asciinema.org/a/1275031)

Two `maki-fork` sessions in separate directories take a task each — a read-only audit over ssh and
a web research question — and report back with `type=status` and `type=reply`. Every message shows
up as a framed box in the sender's and the receiver's pane. The [recording](https://asciinema.org/a/1275031)
is two minutes; the GIF above is cut from it.

## Requirements

- maki 0.7.4 or newer
- Linux or macOS (Unix domain sockets)

## Install

The fork's `master` branch is the mainline: everything documented on this page — task state, the peer registry, title routing, fleet mode — lives on this repository, not on the upstream one.

Either add the package to `~/.config/maki/init.lua`:

```lua
maki.pack.add({
  "https://github.com/iMilnb/maki-peons",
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

Restart maki and approve the permissions it asks for. Upgrading a live session needs a full restart too: as of maki 0.7.4 `/reload` does not re-run config-dir plugins (verified with a peer — no rebind, no re-announce). A symlink works too (`ln -s .../maki-peons/plugin/intercom.lua ~/.config/maki/lua/intercom.lua`), which makes every `git pull` live at the next restart.

## Usage

The `intercom` tool takes four fields:

| Field       | Type   | Description                                                        |
|-------------|--------|--------------------------------------------------------------------|
| `to`        | string | Target session: its title or its id                                |
| `content`   | string | Message body; markdown is fine                                     |
| `type`      | string | `task` (default), `reply`, `question` or `status`                  |
| `reply_to`  | string | Task id for a `reply` or `status`                                  |
| `state`     | string | Task state on a `reply`/`status` (see [Task state](#task-state))   |
| `artifacts` | array  | Up to 8 `{path, note}` files instead of pasted content             |

The target is another session's **title**: what `/rename` sets, or the title maki gave the session, falling back to its working-directory basename while the title is still the default. A session **id** always works too, even after a rename — `/intercom` prints yours and received boxes show the sender's id. `MAKI_PEONS_NAME` pins a session to a fixed title that `/rename` cannot move. Titles are not unique: a target matching several live sessions is refused with the candidate list (model, cwd, dates, id) — ask the user which one, then resend to its id. A name with no live announcement still probes the legacy `<name>.sock`, so peers running the pre-registry plugin stay reachable. The target itself is validated first: empty, `.`/`..`, or anything containing separators is refused before any connect is attempted.

Message types:

- **task** — assign work; the sender gets a task id and tracks it to a terminal state.
- **reply** — answer a task (`reply_to` = task id); closes it as `completed` unless another `state` is given.
- **question** — ask something without assigning work; referencing a task marks it `input_required`.
- **status** — short progress note; `state="working"` marks a task picked up.

`/intercom` prints the session's socket and the rule that named it, every announcing peer — name, id, tier, model, role, with `(heartbeat lost)` on dead sessions and `(legacy: socket only, no announcement)` on peers still running the pre-registry plugin — the state of every task it sent, and the received tasks it still owes an answer to.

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

## Task state, the peer registry and artifacts

Three ideas taken from the A2A protocol, kept local. A2A's *transport* — HTTP, JSON-RPC, SSE, auth — is built for the opposite situation from this one: agents in different stacks, across organisational boundaries, reachable only over the network. Two makis in one container share a filesystem, a Unix socket and a human watching both panes; a transport layer would buy nothing. What was missing is A2A's coordination vocabulary, so that is what this takes, without the transport — the wire stays one JSON object per line. What each piece adds:

- **Task state** — accountability: who owns a task, whether it is stuck, and what is owed back.
- **The peer registry** — discoverability: who is on the wire, what they work on, and whether they are still alive.
- **Artifacts** — large payloads: dmesg, build logs and patch series travel as paths on the shared filesystem instead of as message bodies.

All three only add optional fields, so a peer running an older version of the plugin interoperates unchanged; the legacy name socket keeps those peers reachable in both directions.

### Task state

Before this, a task with no reply was indistinguishable from a task being worked on. A sent task is now tracked from `submitted` through `working` to a terminal `completed`, `failed` or `cancelled`. A `question` carrying `reply_to` marks the task `input_required` — the receiving session is blocked and waiting on the other side, which is the state long builds actually produce when they need input from the sender. The state arrives on an optional `state` field of `reply`/`status` messages; without one the old behaviour applies (`status` acknowledged, `reply` done). Terminal states are never reopened, and `/intercom` lists open tasks with state and age, flagging anything still silent after five minutes as `STALE`.

### The peer registry

Once more than two sessions share a socket directory, "who is on the wire" stops being obvious. Each session writes `peers/<id>.json` beside its socket: id, name, cwd, project, socket path, model, the one-line role from `MAKI_PEONS_ROLE`, and the capability metadata `MAKI_PEONS_TIER` (`strong`, `medium` or `light`) and `MAKI_PEONS_CAPS` used for fleet routing — then refreshes the file every 10 seconds. Readers treat an announcement older than 30 seconds as a dead session, so a crash self-expires from `/intercom` instead of needing a shutdown hook.

The announced model comes from the session itself, so switching models needs neither `/reload` nor env; `MAKI_PEONS_MODEL` exists only to announce something else on purpose. A `/rename` re-announces under the new title as soon as the event arrives.

```sh
MAKI_PEONS_ROLE="kernel/sched; runs the qemu nightly" maki

# same, as a puppet of a stronger master
MAKI_PEONS_ROLE="kernel/sched; runs the qemu nightly" \
MAKI_PEONS_TIER=medium \
MAKI_PEONS_CAPS="build,qemu,dmesg" maki
```

`/intercom` lists every announcement — name, id, tier, model, role — and marks ones whose heartbeat stopped `(heartbeat lost)`. Role, tier and caps are read from the environment at announce time, so they cannot drift, but neither can they change during a session.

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
MAKI_MASTER=1 MAKI_PEONS_NAME=master MAKI_PEONS_TIER=strong maki

# puppet: capable, but less precise than the master
MAKI_PEONS_NAME=iq4 MAKI_PEONS_TIER=medium \
MAKI_PEONS_CAPS="build,bisect,qemu" maki

# puppet: mechanical work only
MAKI_PEONS_NAME=iq3 MAKI_PEONS_TIER=light \
MAKI_PEONS_CAPS="grep,rename,log-triage" maki
```

Each puppet announces the model its own session runs, so there is nothing to set for it; `MAKI_PEONS_NAME` pins the title so a `/rename` cannot move the address the master dispatches to.

`MAKI_MASTER=1` registers the `maki_fleet` tool and a master-side prompt hint in that session only:

- `action="list"` — live peers with tier, model and capabilities, plus stale cards. Each tier is annotated with what it means for the routing decision:

  | Tier | What the master should assume |
  |------|--------------------------------|
  | `strong` | reasons at master level; open-ended work is fine |
  | `medium` | smart but less precise than the master; review its output before accepting |
  | `light` | mechanical only (greps, renames, formats, log triage); exact steps, verify everything |

- `action="dispatch"` — send one task brief (`goal`, numbered `steps`, `avoid`, `report`). The brief renders as a rigid GOAL / STEPS / DO NOT / REPORT block, because puppet models follow numbered steps far better than prose and the REPORT line defines *done* before the work starts. A `light`-tier puppet additionally gets a `MUST DO` close-the-loop line inside its received box.
- `action="status"` — rollup per `plan="name"`: finished/total, plus every open task with state, age and STALE flags. A task sitting at `input_required` is the master's to unblock; a STALE one gets one clearer resend, then the user is told.
- `action="broadcast"` — one announcement (`content`) to every live peer at once. It arrives as a 📢 box the puppets owe no reply to — no task, no tracking, stale sessions skipped and reported. Announcements only ("pause work", "host reboots at 18:00"); work goes through `dispatch`, and one broadcast replaces N messages rather than repeating them.

In practice the master's first call and one routed dispatch look like this — the tier notes arrive with the fleet, so the routing model cannot miss them:

```lua
maki_fleet({ action = "list" })
-- fleet (you are the master):
--   you: master (id 01JG4X2P9RKQ5V7WZT3YBNCM) [strong]  ($MAKI_MASTER)
--   iq3  (id 01JG4X5M6T8V0WJ4KN7RDPSF2A)  live [light] — mechanical work only; exact steps, verify everything  model: IQ3_S  caps: grep,rename,log-triage
--   iq4  (id 01JG4X8B3F1Y0WQ6DH2RKT9VZE)  live [medium] — smart but less precise than you; review what it reports  model: Qwen3-Coder-UD-IQ4_XS  caps: build,bisect,qemu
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
-- ✓ task #c3d4e5 → iq4 (01JG4X8B3F1Y0WQ6DH2RKT9VZE)  (plan boot-hang)
-- the puppet receives a GOAL / STEPS / DO NOT / REPORT block, not prose
```

Later, with a second brief out to `iq3`, the campaign is one call:

```lua
maki_fleet({ action = "status", plan = "boot-hang" })
--   plan "boot-hang": 1/2 finished — 1 completed, 1 input_required
--     #c3d4e5 → iq4 [input_required] 6m ago
```

And the greeting case that motivated `broadcast` — one call, every pane hears it, nobody owes a reply:

```lua
maki_fleet({ action = "broadcast", content = "Hello fleet — standing by for tasks." })
-- ✓ broadcast → iq3, iq4 (2 delivered)
```

The loop itself is the existing plumbing: a dispatched task is injected into the puppet's session, its replies and states advance the task in the master's registry, artifacts come back as paths. What the plugin cannot do is start puppets — there is no process API — so `list` reports it `STALE — heartbeat lost` and you start that maki yourself. Plans live in memory like the task registries: a master restart forgets them.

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
      MAKI_PEONS_DIR: /run/intercom
      MAKI_PEONS_NAME: orchestrator
  maki-b:
    <<: *maki
    environment:
      <<: *env
      MAKI_PEONS_NAME: worker
```

Four things to get right:

- **`MAKI_PEONS_DIR`** moves the socket folder. It is expanded with `maki.fs.abspath`, so `~/shared/intercom` works and a relative value resolves against the session's directory — pass an absolute path inside the mount. Reading it costs the `env` permission; without that grant the plugin loads and quietly uses the default path, so check the `(source)` suffix in the log line or in `/intercom` to see which rule won.
- **Same UID.** `bind()` creates the socket `0777 & ~umask`, so `connect()` fails for a different UID even though the file is visible. Run the containers with `--user $(id -u):$(id -g)`, or a shared group with a `0002` umask.
- **Distinct names.** Sockets are per session (`s-<id>.sock`), so two containers starting in `/work` no longer collide at bind time. Titles still collide: sending to the shared `work` errors with the candidate list instead of reaching the wrong pane. Pin one with `MAKI_PEONS_NAME` — which is what the example above does; the value must be one non-empty path component, and anything else — empty, `..`, a separator — is warned about and ignored.
- **Local filesystem only.** A bind mount, named volume or tmpfs on the host is fine; NFS is unreliable for sockets, and no shared filesystem crosses machines.

The environment variables used to be named `MAKI_INTERCOM_*`. Those names still work — the plugin honours them and warns once per variable — so containers built before the rename keep talking while their compose files catch up.

A container that exited leaves its socket files behind — there is no shutdown hook — but its announcement goes stale within 30 seconds and `/intercom` marks it `(heartbeat lost)`; delete the `.sock` by hand once the container is gone for good.

## How it works

- Each session binds `<socket-dir>/s-<session-id>.sock` at plugin load, plus a legacy `<name>.sock` alias so senders using either generation reach it — `<name>` is `$MAKI_PEONS_NAME` when set, otherwise the basename of the working directory. The session id is maki's own id; plugin load can run before a session exists, so the listener waits briefly for one before binding. The directory is `$MAKI_PEONS_DIR` when set, otherwise `~/.local/state/maki/intercom`, and `/tmp/maki-intercom` when no home directory is available. `/intercom` and the startup log name the rule that won for both.
- The session's *title* — `$MAKI_PEONS_NAME` pin, else the live title (`/rename`), else the cwd basename — is what peers address it by; it is re-derived before every send, so a rename is picked up without a reload.
- A socket path longer than 100 bytes is warned about: `struct sockaddr_un` holds about 107 on Linux and 103 on macOS, which deep mount paths can exceed.
- The protocol is one JSON object per line, capped at 1 MiB. The receiver accepts only objects. Outgoing messages carry `v: 2` and the optional `state`/`artifacts` fields; receivers ignore unknown fields, so any version of the plugin talks to any other.
- After binding, a session announces itself as `<socket-dir>/peers/<id>.json` and rewrites the file every 10 seconds (see [The peer registry](#the-peer-registry)); readers treat anything older than 30 seconds as dead, so crashed sessions expire from listings without a cleanup hook. Announcing is best-effort: a failure is logged and the listener runs anyway — the message path never consults the registry, only name *resolution* does, and an unresolved name still probes the legacy socket.
- `maki.session.read` supplies the title and the model to announce, and `SessionTitleChanged`/`SessionCwdChanged` autocmds re-announce the moment a rename lands; on a maki build without those APIs every call is guarded and the plugin degrades to the load-time name and an optional `MAKI_PEONS_MODEL` instead of failing to load.
- An incoming message is rendered as a box and injected with `maki.session.prompt` into the focused session. While that session is busy, maki queues the prompt and delivers it when the turn reaches it; the queue survives a running tool call.
- maki strips leading newlines from a user prompt and puts its `you>` label on the first line. The injected text therefore starts with a single space line, so the box begins on its own line and the top border stays aligned with the body.
- If the prompt call fails, the plugin falls back to `maki.session.notify(..., { wake = true })` so the message is not lost.
- The listener logs accept errors and retries instead of dying. A connection is handled in its own task, and a handler error cannot take the listener down.
- Box widths are measured in terminal cells (`maki.ui.display_width`), so emojis, umlauts and CJK stay aligned. Long lines wrap instead of being truncated — the box is also what the receiving agent reads.

## Permissions

| Permission      | Why                                                          |
|-----------------|--------------------------------------------------------------|
| `fs_read`       | Find the home directory, read peer announcements, probe artifact paths |
| `fs_write`      | Create the folder, remove a stale socket file, write the announcement |
| `env`           | Read `MAKI_PEONS_DIR`, `MAKI_PEONS_NAME`, `MAKI_PEONS_ROLE`, `MAKI_PEONS_TIER`, `MAKI_PEONS_MODEL`, `MAKI_PEONS_CAPS`, `MAKI_MASTER` |
| `run`           | Bind and connect Unix sockets (`maki.net`)                   |
| `agent`         | Start a turn in the receiving session                         |
| `session_write` | Inject the message as a prompt                                |

No network permission is requested. The plugin never opens a TCP connection.

## Security

Without the override the sockets live in a directory under your home, so another local user can neither pre-create the directory nor replace a socket. Only processes running as you can connect, and that is the trust boundary: treat incoming messages like any other prompt from another agent, not like a signed instruction.

That guarantee depends on the directory. `/tmp/maki-intercom`, used when no home directory is available, is world-writable: any local user can create the directory, replace a socket and read what arrives, so treat messages there as coming from anyone on the machine.

`MAKI_PEONS_DIR` widens that boundary to whatever the directory you point at allows, which is why the containers recipe keeps every container on one UID. Nothing in the protocol authenticates the sender.

The protocol has no authentication or encryption. It is a local IPC convenience, not a transport for untrusted hosts.

## Limitations

- Two sessions can announce the same title — two checkouts both called `api`, or two containers both starting in `/work`. Sending to the shared title is then refused with the candidate list instead of silently reaching the wrong pane: address the one you want by id, or pin `MAKI_PEONS_NAME` on one of them. The primary `s-<id>.sock` sockets never collide, but the legacy `<name>.sock` alias can still collide the old way — the second to load binds over it — and only senders with no announcement to consult depend on it. A reload of the same session is fine: it removes its own stale sockets first.
- The task registries — sent and received — and the master's plans are in memory per process. A restart forgets open tasks, owed replies and plans; the message history stays in the session transcript.
- A master cannot start its puppets: the plugin surface has no process API. `maki_fleet action="list"` reports stale cards; starting those sessions is a shell job.
- A title change is visible to peers when the announcement lands: instantly on builds with the session-title autocmd, within a heartbeat tick otherwise. A socket file left by a crashed session is never removed — its announcement simply goes stale.
- Artifacts assume both sessions can see the same path. The `[missing]` marker is the tell when they cannot; there is no transfer and no fallback.
- Unix only. Windows named pipes are not implemented.

## Related

- [maki-peer](https://github.com/lu-zero/maki-peer) — local peer discovery and observation messaging across Maki, OpenCode, Grok, Vibe and Claude Code. Reach for it when you need one spool across harnesses, broadcast or spawning peers. maki-peons stays maki-native and focuses on addressed, framed conversations.

## Development

Eight standalone tests need only a Lua 5.4+ interpreter:

```sh
lua tests/box.lua         # box renderer
lua tests/socket_dir.lua  # socket directory resolution
lua tests/naming.lua      # display name and session id resolution
lua tests/registry.lua    # peer registry parsing and resolution
lua tests/routing.lua     # end-to-end addressing through the tool
lua tests/lifecycle.lua   # task state transitions
lua tests/artifacts.lua   # artifact validation and rendering
lua tests/master.lua      # master mode helpers
```

Each test extracts its section from `plugin/intercom.lua` and stubs the `maki` APIs it touches. `tests/box.lua` stubs the two `maki.ui` width helpers and checks that every line of every box has the same display width. `tests/socket_dir.lua` checks the override, home and fallback branches — including that an ungranted `env` permission degrades to the default path instead of failing to load. `tests/naming.lua` checks the name precedence — pin, title, cwd — including that a title containing a separator is refused and falls through to the cwd, plus the names rejected as send targets — `to` goes through the same validation after any path reduction. `tests/lifecycle.lua` drives the transition table, including that wire messages without a `state` keep the pre-state behaviour and that terminal states are never reopened. `tests/artifacts.lua` checks the validator (absolute paths, entry limit, note truncation) and the `[ok]`/`[missing]` renderer with a stub probe. `tests/registry.lua` checks TTL freshness, that malformed announcements are skipped whatever shape the directory listing returns, and `resolve_peer`'s order: id, unique name, ambiguity with candidates, legacy probe. `tests/routing.lua` loads the real constants, registry and tool sections over stubbed sockets and walks name, id, legacy and ambiguous sends end to end, including a rename moving the address. `tests/master.lua` checks master-mode detection, plan names, brief lists and formatting, and plan aggregation over an injected task registry.

Repository layout:

```
plugin/intercom.lua   entry file: tools, commands, prompt hints, listener
plugin.toml           manifest and permission request
tests/box.lua         standalone box renderer test
tests/socket_dir.lua  standalone socket directory test
tests/naming.lua      standalone display-name test
tests/registry.lua    standalone peer registry test
tests/routing.lua     standalone routing end-to-end test
tests/lifecycle.lua   standalone task state transition test
tests/artifacts.lua   standalone artifact validation test
tests/master.lua      standalone master mode test
```

## Credits

maki-peons is a fork of [maki-intercom](https://github.com/mounta11n/maki-intercom),
written mostly by **DeepSeek Flash** (`deepseek/deepseek-flash`) running inside maki.
Yazan Agha-Schrader had the idea — inspired by Pi's intercom — and reviewed and tested
the upstream result.

Session-id sockets, title-based addressing and the heartbeat peer registry come
from **@lbartoletti**'s [PR #3](https://github.com/mounta11n/maki-intercom/pull/3),
adapted onto this fork's task-state and fleet stack; the fork's own layers — task
state, the peer registry, fleet mode with broadcasts — were built by maki agents
coordinated by **@iMilnb**.

## License

MIT
