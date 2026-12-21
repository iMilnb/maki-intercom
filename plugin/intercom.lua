-- maki-intercom: agent-to-agent messaging between maki sessions.
-- Every session binds <socket-dir>/s-<session-id>.sock and announces itself
-- as peers/<id>.json — a heartbeat refreshed every 10 seconds; readers
-- treat anything older than 30 as dead. Peers address it by title (pinned
-- with MAKI_PEONS_NAME, else the live /rename title, else the working
-- directory basename) or by session id; a legacy <name>.sock alias keeps
-- pre-registry senders working. MAKI_PEONS_DIR moves the directory;
-- defaults are ~/.local/state/maki/intercom and /tmp/maki-intercom without
-- a home directory. Incoming messages are injected as framed boxes so the
-- agent and the user can tell them apart from typed input. Tasks are tracked
-- through explicit states (working, input_required, completed, failed,
-- cancelled); the announcement lets /intercom show who is on the wire, what
-- they own (MAKI_PEONS_ROLE tags it) and which model they run.
--
-- Under the home directory the socket path is user-private: other local users
-- can neither create the directory nor connect to the sockets inside it. The
-- /tmp/maki-intercom fallback is world-writable, so that guarantee does not
-- hold there.

local SOCKET_DIR_NAME = "intercom"
local SOCKET_DIR_ENV = "MAKI_PEONS_DIR"
local SOCKET_DIR_ENV_LEGACY = "MAKI_INTERCOM_DIR"
local NAME_ENV = "MAKI_PEONS_NAME"
local NAME_ENV_LEGACY = "MAKI_INTERCOM_NAME"
local ROLE_ENV = "MAKI_PEONS_ROLE"
local ROLE_ENV_LEGACY = "MAKI_INTERCOM_ROLE"
local TIER_ENV = "MAKI_PEONS_TIER"
local TIER_ENV_LEGACY = "MAKI_INTERCOM_TIER"
local CAPS_ENV = "MAKI_PEONS_CAPS"
local CAPS_ENV_LEGACY = "MAKI_INTERCOM_CAPS"
local MODEL_ENV = "MAKI_PEONS_MODEL"
local MODEL_ENV_LEGACY = "MAKI_INTERCOM_MODEL"
local MASTER_ENV = "MAKI_MASTER"
local PEERS_DIR_NAME = "peers"
local FALLBACK_SOCKET_DIR = "/tmp/maki-intercom"
local MAX_BOX_WIDTH = 70   -- total terminal cells, borders included
local MIN_BOX_INNER = 16   -- keep tiny messages from collapsing
local MAX_MESSAGE_BYTES = 1024 * 1024
local MAX_ARTIFACTS = 8
local MAX_ARTIFACT_NOTE = 120
local MAX_ROLE_LEN = 80
local MAX_CAPS_LEN = 120
local MAX_MODEL_LEN = 64 -- fits a full provider/quant name, not cut mid-word
local MAX_PLAN_LEN = 40
local MAX_BRIEF_STEPS = 8
local MAX_BRIEF_AVOID = 4
local MAX_BROADCAST_LEN = 400  -- one-line announcement cap
local MAX_BROADCAST_PEERS = 16 -- fan-out fuse against a looping master
local PEER_TTL_SECONDS = 30  -- an announcement older than this is stale
local HEARTBEAT_SECONDS = 10 -- announcement refresh cadence
local PEER_GONE_SECONDS = 3 * 3600 -- dead past this, its peer file is deleted
local DEFAULT_SESSION_TITLE = "New session"

-- Sent tasks: task_id → { to, to_id, sent_at, state, content_preview, plan }
local registry = {}
-- Received tasks we have not answered yet: task_id → { from, received_at, answered, content_preview }
local incoming = {}
-- Plans (master side): plan name → { created_at, task_ids = { id, ... } }
local plans = {}
local counter = 0

-- ─── helpers ──────────────────────────────────────────────────────────────

local warned_legacy = {}
local function env_get(primary, legacy)
  -- The variables were renamed with the repository: MAKI_PEONS_* is
  -- canonical, MAKI_INTERCOM_* is still honoured so containers built before
  -- the rename keep working — warned once per variable so the operator
  -- knows to move over. pcall-style: succeeded, value.
  local ok, val = pcall(maki.uv.os_getenv, primary)
  if not ok then return false, nil end
  if val ~= nil then return true, val end
  if legacy == nil then return true, nil end
  local lok, lval = pcall(maki.uv.os_getenv, legacy)
  if not lok then return false, nil end
  if lval ~= nil and not warned_legacy[legacy] then
    warned_legacy[legacy] = true
    maki.log.warn("intercom: " .. legacy .. " is deprecated, rename it to " .. primary)
  end
  return true, lval
end

local function short_id()
  counter = counter + 1
  local sec, usec = maki.uv.gettimeofday()
  return string.format("%x%03x", sec % 0xffffff, (usec + counter) % 0x1000)
end

local function cwd_basename()
  local cwd = maki.uv.cwd()
  -- uv.cwd() is nil when the working directory cannot be read, and
  -- fs.basename() takes a string. current_name() runs at module load, so an
  -- unguarded call here would take the whole plugin down with it.
  if type(cwd) ~= "string" or cwd == "" then return "unknown" end
  return maki.fs.basename(cwd) or "unknown"
end

-- The name is also the socket file's base name, so it has to stay one path
-- component: no separator, no traversal, nothing empty.
local function valid_peer_name(name)
  if type(name) ~= "string" or name == "" or name == "." or name == ".." then return false end
  if name:find("[/\\]") or name:find("\0") then return false end
  return true
end

-- The display name follows the session. MAKI_PEONS_NAME pins it (two
-- containers sharing a basename, or a fleet wanting names stable across
-- renames); else it is the session title — what /rename sets or maki's
-- auto-generated title — when that differs from maki's default; else the
-- cwd basename, as before. session.read is guarded: builds without it just
-- skip the title step. Returns the name and a short label for its source.
local function current_name(snap)
  local ok, override = env_get(NAME_ENV, NAME_ENV_LEGACY)
  if ok and override ~= nil then
    local pinned = tostring(override):match("^%s*(.-)%s*$")
    if valid_peer_name(pinned) then return pinned, "$" .. NAME_ENV end
    maki.log.warn("intercom: ignoring " .. NAME_ENV .. " '" .. tostring(override)
      .. "': the peer name must be one non-empty path component")
  end
  if snap == nil then
    local rok, read = pcall(maki.session.read)
    snap = rok and type(read) == "table" and read or nil
  end
  local title = snap and snap.title
  if type(title) == "string" and title ~= "" and title ~= DEFAULT_SESSION_TITLE then
    local folded = title:gsub("%s+", " "):match("^%s*(.-)%s*$")
    if valid_peer_name(folded) then return folded, "title" end
    maki.log.warn("intercom: ignoring session title '" .. title
      .. "': not usable as one path component")
  end
  return cwd_basename(), "cwd"
end

-- The stable address: maki's session id. Plugin load can run before any
-- session is focused, so fall back to a cwd label until the listener
-- resolves the real id; a headless sender without a session keeps the label.
local function stable_id()
  local ok, sid = pcall(maki.session.current)
  if not ok or not sid then return "cwd-" .. cwd_basename() end
  return tostring(sid)
end

-- Returns the directory and a short label for where it came from, so /intercom
-- can show which rule produced the path.
local function socket_dir()
  -- pcall: os_getenv raises when the plugin was not granted `env`. An unset
  -- override must not be fatal, the default path is a fine fallback.
  local ok, override = env_get(SOCKET_DIR_ENV, SOCKET_DIR_ENV_LEGACY)
  if ok and type(override) == "string" and override ~= "" then
    -- abspath expands ~/ and makes a relative value absolute against cwd.
    return maki.fs.abspath(override), "$" .. SOCKET_DIR_ENV
  end

  local home = maki.uv.os_homedir()
  if home and home ~= "" then
    return maki.fs.joinpath(home, ".local", "state", "maki", SOCKET_DIR_NAME), "state dir"
  end

  return FALLBACK_SOCKET_DIR, "fallback"
end

local SOCKET_DIR, SOCKET_DIR_SOURCE = socket_dir()

-- The real session id can arrive only after load (no session focused yet);
-- everything embedding it (socket name, announcement, sender label) follows
-- these two, refreshed by ensure_session_id/announce in the listener.
local session_id = stable_id()
local session_name, SESSION_NAME_SOURCE = current_name()
-- The path start_listener actually bound; announcements advertise this so
-- name and id resolution always connect to a listening socket, even if the
-- real session id is adopted later by the heartbeat.
local bound_socket = nil

local function socket_path(sid)
  return SOCKET_DIR .. "/s-" .. sid .. ".sock"
end

-- Pre-registry builds bound <name>.sock (the pinned or cwd label). Keep
-- binding that path as an alias so un-updated senders still reach this
-- session; it is a load-time snapshot, best effort: a same-name session
-- may already own it, in which case the primary socket still works.
local function legacy_socket_path()
  return SOCKET_DIR .. "/" .. session_name .. ".sock"
end

-- ─── box formatting ───────────────────────────────────────────────────────
-- Widths are terminal cells, not bytes: maki.ui.display_width counts emojis,
-- umlauts and wide CJK the way the renderer draws them. Long lines wrap
-- instead of being cut, because the box itself is what the other agent reads.

local function split_lines(text)
  text = (text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "    ")
  local lines = {}
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      table.insert(lines, text:sub(pos))
      break
    end
    table.insert(lines, text:sub(pos, nl - 1))
    pos = nl + 1
  end
  -- A trailing newline is a terminator, not a blank line.
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines)
  end
  if #lines == 0 then lines[1] = "" end
  return lines
end

local function split_head(line, max_width)
  local head = maki.ui.truncate_text(line, max_width).head
  if head == line then return line, nil end
  -- Prefer the last space so words stay whole; fall back to a hard break.
  local cut
  for i = #head, 1, -1 do
    if head:sub(i, i) == " " then cut = i break end
  end
  if cut and cut - 1 >= math.floor(max_width / 2) then
    local rest = head:sub(cut + 1) .. line:sub(#head + 1)
    return head:sub(1, cut - 1), rest
  end
  return head, line:sub(#head + 1)
end

local function wrap_line(line, max_width)
  local out = {}
  local rest = line
  while true do
    if maki.ui.display_width(rest) <= max_width then
      table.insert(out, rest)
      return out
    end
    local head, tail = split_head(rest, max_width)
    table.insert(out, (head:gsub("%s+$", "")))
    rest = (tail or ""):gsub("^%s+", "")
    if rest == "" then return out end
  end
end

local function make_box(label, content)
  local inner_max = MAX_BOX_WIDTH - 4
  label = tostring(label or "?")
  if maki.ui.display_width(label) > inner_max - 2 then
    label = maki.ui.truncate_text(label, inner_max - 3).head .. "…"
  end

  local lines = {}
  local widest = 0
  for _, raw in ipairs(split_lines(content)) do
    for _, line in ipairs(wrap_line(raw, inner_max)) do
      table.insert(lines, line)
      local w = maki.ui.display_width(line)
      if w > widest then widest = w end
    end
  end

  local inner = math.max(widest, maki.ui.display_width(label) + 1, MIN_BOX_INNER)
  inner = math.min(inner, inner_max)
  local total = inner + 4

  local top_prefix = "┌─ " .. label .. " "
  local top = top_prefix
    .. string.rep("─", math.max(0, total - maki.ui.display_width(top_prefix) - 1))
    .. "┐"

  local body = {}
  for _, line in ipairs(lines) do
    local pad = inner - maki.ui.display_width(line)
    if pad < 0 then pad = 0 end
    table.insert(body, "│ " .. line .. string.rep(" ", pad) .. " │")
  end

  local bottom = "└" .. string.rep("─", total - 2) .. "┘"
  return top .. "\n" .. table.concat(body, "\n") .. "\n" .. bottom
end

-- ─── protocol ─────────────────────────────────────────────────────────────
-- One JSON object per line, UTF-8. The receiver reads until the first
-- newline, caps the frame at 1 MiB and rejects anything but an object.

local function send_json(conn, obj)
  local data, err = maki.json.encode(obj)
  if not data then return err end
  local ok, werr = conn:write(data .. "\n")
  return werr
end

local function recv_json(conn)
  local buf = ""
  while true do
    local chunk, err = conn:read()
    if err then return nil, err end
    if not chunk then
      if buf == "" then return nil, "empty" end
      break
    end
    buf = buf .. chunk
    if #buf > MAX_MESSAGE_BYTES then return nil, "message too large" end
    if buf:find("\n") then break end
  end
  local decoded, derr = maki.json.decode(buf)
  if not decoded then return nil, "json decode: " .. (derr or "?") end
  if type(decoded) ~= "table" then return nil, "message is not an object" end
  return decoded
end

-- The header line of a task message, shared by the outgoing box and the
-- incoming one so both sides show the same "[task #id · plan p]" tag.
local function task_header(msg)
  local line = ""
  if type(msg.id) == "string" and msg.id ~= "" then
    line = "[" .. tostring(msg.type or "task") .. " #" .. msg.id
    if type(msg.plan) == "string" and msg.plan ~= "" then
      line = line .. " · plan " .. msg.plan
    end
    line = line .. "]"
  elseif type(msg.reply_to) == "string" and msg.reply_to ~= "" then
    line = "[reply to #" .. msg.reply_to .. "]"
  end
  return line
end

local function peer_socket(peer)
  if peer.legacy_name then
    return SOCKET_DIR .. "/" .. peer.legacy_name .. ".sock"
  end
  if type(peer.socket) == "string" and peer.socket ~= "" then
    return peer.socket
  end
  return socket_path(peer.id)
end

-- Connect, send, close in one place so no validation path can leak a live
-- connection. `peer` comes from resolve_peer; legacy peers reach their name
-- socket. Returns an error string, nil on success.
local function deliver(peer, msg)
  local conn, err = maki.net.connect_unix(peer_socket(peer), { timeout = 10 })
  if not conn then
    return "cannot reach '" .. peer.name .. "' (" .. peer.id .. "): " .. (err or "?")
      .. "\nIs maki running there with the intercom plugin?"
  end
  local serr = send_json(conn, msg)
  conn:close()
  if serr then return "send failed: " .. serr end
  return nil
end

-- Box an outgoing message the way the tool result renders it.
local function send_box(msg)
  local label = "📤 → " .. tostring(msg.to)
  local box_body = ""
  local header = task_header(msg)
  if header ~= "" then box_body = header .. "\n" end
  box_body = box_body .. tostring(msg.content or "")

  local buf = maki.ui.buf()
  for line in make_box(label, box_body):gmatch("([^\n]*)\n?") do
    if line ~= "" then buf:line(line) end
  end
  return buf
end

-- ─── task state ───────────────────────────────────────────────────────────
-- Sent tasks are tracked from send to a terminal state, borrowing the task
-- lifecycle of agent-protocol designs (A2A) without the HTTP transport.
-- States travel on an optional `state` field of reply/status/question
-- messages. Peers on the old wire never send one and get the old behaviour
-- (ack for status, done for reply), so both versions interoperate.

local OPEN_STATES = {
  submitted = true, working = true, input_required = true, ack = true,
}
local VALID_STATES = {
  submitted = true, working = true, input_required = true,
  ack = true, completed = true, failed = true, cancelled = true,
}
local STALE_AFTER = 300 -- seconds without any word back before /intercom flags a task

local function normalise_state(v)
  if type(v) ~= "string" then return nil end
  local s = v:lower()
  if VALID_STATES[s] then return s end
  return nil
end

-- The state a tracked task moves to when a message referencing it arrives,
-- or nil for no change. Terminal states are never reopened, and a message
-- that does not carry reply_to references nothing.
local function next_task_state(entry, msg_type, msg)
  if not entry or not OPEN_STATES[entry.state] then return nil end
  if not msg.reply_to then return nil end
  if msg_type == "question" then return "input_required" end
  if msg_type == "reply" or msg_type == "status" then
    local explicit = normalise_state(msg.state)
    if explicit then return explicit end
    return msg_type == "reply" and "completed" or "ack"
  end
  return nil
end

-- ─── artifacts ────────────────────────────────────────────────────────────
-- Large payloads (dmesg, build logs, patch series) travel as paths on a
-- shared filesystem instead of bytes inside the message frame.

local function normalise_artifacts(list)
  if list == nil then return {} end
  if type(list) ~= "table" then return nil, "artifacts must be an array" end
  if #list > MAX_ARTIFACTS then
    return nil, "artifacts: at most " .. MAX_ARTIFACTS .. " entries"
  end
  local out = {}
  for i, a in ipairs(list) do
    if type(a) ~= "table" then
      return nil, "artifacts[" .. i .. "] must be an object"
    end
    local path = a.path
    if type(path) ~= "string" or path == "" then
      return nil, "artifacts[" .. i .. "].path must be a non-empty string"
    end
    if path:sub(1, 1) ~= "/" then
      return nil, "artifacts[" .. i .. "].path must be absolute: " .. path
    end
    out[i] = {
      path = path,
      note = type(a.note) == "string" and a.note:sub(1, MAX_ARTIFACT_NOTE) or nil,
    }
  end
  return out
end

-- One line per artifact, with an existence marker: the shared filesystem is
-- an assumption, and a missing path means that assumption broke, so say so
-- instead of letting the receiver hunt for the file.
local function format_artifacts(list, probe)
  local lines = { "📦 artifacts:" }
  for _, a in ipairs(list) do
    local path = tostring(a.path or "?")
    local line = "  " .. path .. " [" .. (probe(path) and "ok" or "missing") .. "]"
    if type(a.note) == "string" and a.note ~= "" then line = line .. "  " .. a.note end
    table.insert(lines, line)
  end
  return lines
end

-- ─── peer registry ────────────────────────────────────────────────────────
-- Each session announces itself in peers/<session-id>.json beside its
-- sockets: id, current display name, cwd, project, model, and this fork's
-- capability fields (role/tier/caps) for fleet routing — plus a heartbeat
-- stamp. A peer whose announcement is older than PEER_TTL_SECONDS is dead
-- (its process is gone or froze), and its socket file does not prove
-- otherwise, so resolution only trusts fresh entries. The addressing model
-- comes from upstream PR #3 by @lbartoletti, merged with the card fields.

local function peer_role()
  local ok, override = env_get(ROLE_ENV, ROLE_ENV_LEGACY)
  if not ok or override == nil then return "" end
  local role = tostring(override):match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
  if #role > MAX_ROLE_LEN then role = role:sub(1, MAX_ROLE_LEN) end
  return role
end

-- Capability metadata for a master routing work between sessions of unequal
-- strength. The tier says how much to trust the output, not just which model
-- answers:
--   strong — peer reasons at master level; hand it open-ended reasoning
--   medium — capable but less precise than a stronger peer; review results
--   light  — mechanical work only (greps, renames, formats, log triage);
--            exact steps, verify everything it reports back
local TIERS = { strong = true, medium = true, light = true }

local function peer_tier()
  local ok, override = env_get(TIER_ENV, TIER_ENV_LEGACY)
  if not ok or override == nil then return "" end
  local tier = tostring(override):match("^%s*(.-)%s*$"):lower()
  if tier == "" then return "" end
  if TIERS[tier] then return tier end
  maki.log.warn("intercom: ignoring " .. TIER_ENV .. " '" .. tostring(override)
    .. "': expected strong, medium or light")
  return ""
end

local function peer_caps()
  local ok, override = env_get(CAPS_ENV, CAPS_ENV_LEGACY)
  if not ok or override == nil then return "" end
  local caps = tostring(override):match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
  if #caps > MAX_CAPS_LEN then caps = caps:sub(1, MAX_CAPS_LEN) end
  return caps
end

-- MAKI_PEONS_MODEL overrides the announced model; without it the session
-- snapshot's own model is announced. Free-form ("Qwen3-Coder-UD-IQ4_XS"),
-- so a master sees the actual model next to the tier instead of guessing.
local function peer_model()
  local ok, override = env_get(MODEL_ENV, MODEL_ENV_LEGACY)
  if not ok or override == nil then return "" end
  local model = tostring(override):match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
  if #model > MAX_MODEL_LEN then model = model:sub(1, MAX_MODEL_LEN) end
  return model
end

-- Cached for the incoming handler: a light-tier session gets a stronger
-- close-the-loop nudge on every task it receives. Announcements re-read the
-- tier live (announce_tier); the cache exists so the warning fires once.
local PEER_TIER = peer_tier()

-- Tier for the announcement: cheap re-read each time, no warning here —
-- peer_tier() already reported a bad value once at load.
local function announce_tier()
  local ok, override = env_get(TIER_ENV, TIER_ENV_LEGACY)
  if not ok or override == nil then return "" end
  local tier = tostring(override):match("^%s*(.-)%s*$"):lower()
  return TIERS[tier] and tier or ""
end

local function peer_path(id)
  return SOCKET_DIR .. "/" .. PEERS_DIR_NAME .. "/" .. id .. ".json"
end

-- At plugin load no session may be focused yet, so the id can still be the
-- cwd label. Worse, a process that resumed an old conversation learns a
-- fresh startup id first and only later focuses the resumed session, so
-- the id captured at load silently becomes a ghost: its snapshot reads
-- empty (model and title drop out unnoticed) and SessionTitleChanged stops
-- matching. Follow session.current() on every heartbeat, not just while
-- the label is `cwd-`: adopt a changed id, re-read the name from the real
-- snapshot, and delete the superseded peer file so the ghost does not
-- linger as a duplicate routable entry. Returns false only while still
-- unresolved, which keeps the pre-bind retry loop honest.
local function ensure_session_id()
  local ok, sid = pcall(maki.session.current)
  if not ok or not sid then return session_id:sub(1, 4) ~= "cwd-" end
  local fresh = tostring(sid)
  if fresh == session_id then return true end
  local previous = session_id
  session_id = fresh
  local rok, snap = pcall(maki.session.read, { session = session_id })
  session_name = current_name(rok and type(snap) == "table" and snap or nil)
  if previous:sub(1, 4) ~= "cwd-" then
    maki.fs.rm(peer_path(previous), { force = true })
    maki.log.info("intercom: session id changed, now " .. session_id)
  end
  return true
end

-- Own announcement: env capability fields win over the session snapshot;
-- model falls back to the snapshot's real model, so a master sees live
-- truth without any env on the puppet.
local function own_snapshot()
  local ok, snap = pcall(maki.session.read, { session = session_id })
  local read = ok and type(snap) == "table" and snap or nil
  local cwd = (read and read.cwd) or maki.uv.cwd()
  local model = peer_model()
  if model == "" and read and type(read.model) == "string" then
    model = read.model:match("^%s*(.-)%s*$"):gsub("[\r\n]+", " "):sub(1, MAX_MODEL_LEN)
  end
  return {
    id = session_id,
    name = session_name,
    project = cwd_basename(),
    cwd = type(cwd) == "string" and cwd or nil,
    socket = bound_socket or socket_path(session_id),
    model = model ~= "" and model or nil,
    role = peer_role(),
    tier = announce_tier(),
    caps = peer_caps(),
    updated_at = read and read.updated_at or nil,
    ts = os.time(),
  }
end

-- maki.fs.mkdir/atomic_write return `true` on success and nil + message on
-- failure: check the success flag, never the first value as an error (a
-- truthy `true` once crashed every announce here by concatenating it).
local function announce()
  local ok, merr = maki.fs.mkdir(SOCKET_DIR .. "/" .. PEERS_DIR_NAME, { parents = true })
  if not ok then
    maki.log.warn("intercom: cannot create peers dir: " .. tostring(merr))
    return
  end
  local data, derr = maki.json.encode(own_snapshot())
  if not data then
    maki.log.warn("intercom: cannot encode announcement: " .. tostring(derr or "?"))
    return
  end
  local wok, werr = maki.fs.atomic_write(peer_path(session_id), data)
  if not wok then
    maki.log.warn("intercom: cannot write announcement: " .. tostring(werr))
  end
end

-- A restart or resume orphans the old peer file within seconds. The fleet
-- view still lists it as STALE — useful for a while, the peer may merely
-- be slow. But a days-old junk file can never go fresh again; it is pure
-- noise. Delete only past a window far wider than the TTL so container
-- clock drift cannot touch a live peer's file, and only files that
-- clearly announced themselves (well-formed JSON with a numeric ts).
local function purge_dead_peers()
  local dir = SOCKET_DIR .. "/" .. PEERS_DIR_NAME
  local files = maki.fs.dir(dir)
  if not files then return end
  local now = os.time()
  for _, entry in ipairs(files) do
    local f = type(entry) == "table" and entry[1] or entry
    local id = type(f) == "string" and f:match("(.*)%.json") or nil
    if id and valid_peer_name(id) then
      local text = maki.fs.read(dir .. "/" .. f)
      local p = text and maki.json.decode(text)
      if type(p) == "table" and type(p.ts) == "number" and now - p.ts > PEER_GONE_SECONDS then
        maki.fs.rm(dir .. "/" .. f, { force = true })
      end
    end
  end
end

-- All announced peers, each entry carrying a `fresh` flag (heartbeat within
-- the TTL). Malformed or unreadable files are skipped. maki.fs.dir may hand
-- back {name, type} pairs instead of bare names; accept both shapes.
local function all_peers()
  local dir = SOCKET_DIR .. "/" .. PEERS_DIR_NAME
  local files = maki.fs.dir(dir)
  local peers, now = {}, os.time()
  if files then
    for _, entry in ipairs(files) do
      local f = type(entry) == "table" and entry[1] or entry
      local id = type(f) == "string" and f:match("(.*)%.json") or nil
      if id and valid_peer_name(id) then
        local text = maki.fs.read(dir .. "/" .. f)
        local p = text and maki.json.decode(text)
        if type(p) == "table" and type(p.id) == "string"
            and type(p.name) == "string" and type(p.ts) == "number" then
          p.fresh = (now - p.ts) <= PEER_TTL_SECONDS
          peers[#peers + 1] = p
        end
      end
    end
  end
  table.sort(peers, function(a, b) return a.name < b.name end)
  return peers
end

-- Resolution only trusts live announcements.
local function list_peers()
  local out = {}
  for _, p in ipairs(all_peers()) do
    if p.fresh then out[#out + 1] = p end
  end
  return out
end

-- One line describing a peer for error listings and status output.
local function describe_peer(p)
  return string.format("%s (id %s, model %s, cwd %s%s, updated %s)",
    p.name, p.id, tostring(p.model or "?"), tostring(p.cwd or "?"),
    (type(p.tier) == "string" and p.tier ~= "") and (", tier " .. p.tier) or "",
    p.updated_at and os.date("%Y-%m-%d %H:%M", p.updated_at) or "?")
end

-- Resolve a user-supplied target to a peer. Ids win; a unique current name
-- resolves; only fresh announcements count. On ambiguity the result is an
-- error listing every candidate (the caller must not guess which session
-- the user meant). Unknown names keep the legacy <name>.sock probe for
-- pre-registry peers, and id-shaped strings go straight to a direct socket
-- connect; a dead one fails at connect with an honest error, never a
-- wrong guess.
local function resolve_peer(to)
  if type(to) ~= "string" then
    return nil, "error: invalid target '" .. tostring(to)
      .. "': expected the peer's current name or session id"
  end
  local target = to
  if target:sub(1, 1) == "/" then
    target = maki.fs.basename(to) or to
  end
  if not valid_peer_name(target) then
    return nil, "error: invalid target '" .. tostring(to)
      .. "': expected the peer's current name or session id, one non-empty path component"
  end
  local peers = list_peers()
  for _, p in ipairs(peers) do
    if p.id == target then return p end
  end
  local matches = {}
  for _, p in ipairs(peers) do
    if p.name == target then matches[#matches + 1] = p end
  end
  if #matches == 1 then return matches[1] end
  if #matches == 0 then
    local id_shaped = #target >= 20 and target:match("^[%w%-]+$") ~= nil
    if id_shaped then
      return { id = target, name = target, legacy_id = true }
    end
    return { id = "legacy-" .. target, name = target, legacy_name = target }
  end
  local lines = { "error: '" .. target .. "' matches " .. #matches
    .. " live sessions. Ask the user (the `question` tool) which one, then send again with to = that session's id:" }
  for _, p in ipairs(matches) do
    lines[#lines + 1] = "  - " .. describe_peer(p)
  end
  return nil, table.concat(lines, "\n")
end

-- Sockets still on disk without a fresh announcement: pre-registry peers
-- (or frozen ones), listed so mixed fleets stay visible.
local function socket_names()
  local names = {}
  local files = maki.fs.dir(SOCKET_DIR)
  if files then
    for _, entry in ipairs(files) do
      local f = type(entry) == "table" and entry[1] or entry
      local n = type(f) == "string" and f:match("(.*)%.sock") or nil
      if n then names[#names + 1] = n end
    end
    table.sort(names)
  end
  return names
end

-- ─── incoming handler ─────────────────────────────────────────────────────

local function handle_incoming(conn)
  local msg, err = recv_json(conn)
  conn:close()
  if not msg then
    maki.log.warn("intercom: bad message: " .. (err or "?"))
    return
  end

  local msg_type = tostring(msg.type or "task")
  local from = tostring(msg.from or "?")
  maki.log.info("intercom: received " .. msg_type .. " from " .. from)

  -- Remember received tasks so /intercom can show what still owes an
  -- answer, and so our own reply can mark one as answered.
  if msg_type == "task" and type(msg.id) == "string" and msg.id ~= "" then
    incoming[msg.id] = {
      from = from,
      from_id = tostring(msg.from_id or ""),
      received_at = os.time(),
      answered = false,
      content_preview = tostring(msg.content or ""):sub(1, 80),
    }
  end

  -- Advance a tracked sent task on any message that references it: replies
  -- and statuses move it forward, a question marks it input_required.
  if type(msg.reply_to) == "string" then
    local entry = registry[msg.reply_to]
    local next_state = next_task_state(entry, msg_type, msg)
    if entry and next_state then entry.state = next_state end
  end

  local sid, sid_err = maki.session.current()
  if not sid then
    maki.log.warn("intercom: no live session to inject into: " .. (sid_err or "?"))
    return
  end
  maki.log.info("intercom: current session " .. sid)

  local label_map = {
    task     = "📥 ← " .. from,
    reply    = "📥 ← " .. from,
    question = "💬 ← " .. from,
    status   = "📊 ← " .. from,
    broadcast = "📢 ← " .. from,
  }
  local label = label_map[msg_type] or ("📥 ← " .. from)

  -- Header line with the task id and plan, if the sender supplied one, plus
  -- the sender's session id so the receiver can reply by id even when
  -- display names are ambiguous or change.
  local task_line = task_header(msg)
  if type(msg.from_id) == "string" and msg.from_id ~= "" then
    if task_line ~= "" then task_line = task_line .. " " end
    task_line = task_line .. "(from " .. msg.from_id .. ")"
  end
  local body = ""
  if task_line ~= "" then body = task_line .. "\n" end
  body = body .. tostring(msg.content or "")
  -- A light-tier model reliably forgets to close its loop; saying it once
  -- more, inside the box it is reading, is what keeps the master's task
  -- from hanging open.
  if msg_type == "task" and PEER_TIER == "light"
      and type(msg.id) == "string" and msg.id ~= "" then
    body = body .. "\n[MUST DO before finishing: intercom type=\"reply\" reply_to=\""
      .. msg.id .. "\" state=completed (or failed). Never end without this reply.]"
  end
  if type(msg.artifacts) == "table" and #msg.artifacts > 0 then
    body = body .. "\n" .. table.concat(
      format_artifacts(msg.artifacts, maki.fs.metadata), "\n")
  end

  local boxed = make_box(label, body)

  -- Inject into the focused session. While that session is busy the prompt
  -- is queued and delivered when the turn reaches it.
  -- maki's user-message renderer strips leading newlines and puts the `you>`
  -- label on the first line. A line with one space survives the strip, so the
  -- box starts on its own line and stays aligned.
  local prompt = " \n" .. boxed .. "\n"
  maki.log.info("intercom: prompting session " .. sid)
  local state, perr = maki.session.prompt(prompt, { session = sid })
  if not state then
    maki.log.warn("intercom: prompt failed (" .. (perr or "?") .. "), falling back to notify")
    local ok, nerr = maki.session.notify(prompt, {
      session = sid,
      wake = true,
      display = label,
    })
    if not ok then
      maki.log.error("intercom: notify failed: " .. (nerr or "?"))
    else
      maki.log.info("intercom: notified " .. msg_type .. " from " .. from)
    end
  else
    maki.log.info("intercom: injected " .. msg_type .. " from " .. from .. " (" .. state .. ")")
  end
end

-- ─── listener ─────────────────────────────────────────────────────────────

local function start_listener()
  local _, mkdir_err = maki.fs.mkdir(SOCKET_DIR, { parents = true })
  if mkdir_err then
    -- Typically a shared mount that is missing, read-only or owned by another uid.
    maki.log.error("intercom: cannot create socket dir " .. SOCKET_DIR
      .. " (" .. SOCKET_DIR_SOURCE .. "): " .. mkdir_err)
    return
  end

  -- At load no session may be focused yet; wait for the real id (40 ×
  -- 250ms) before binding, so the socket, the announcement and the sender
  -- label all carry it. A headless sender without a session keeps the cwd
  -- fallback label.
  for _ = 1, 40 do
    if ensure_session_id() then break end
    maki.async.sleep(250)
  end

  local path = socket_path(session_id)

  -- struct sockaddr_un holds ~107 bytes on Linux and ~103 on macOS.
  if #path > 100 then
    maki.log.warn("intercom: socket path is " .. #path
      .. " bytes and may exceed the OS limit: " .. path)
  end

  -- A reload leaves the old socket file behind; remove it before binding.
  maki.fs.rm(path, { force = true })

  local listener, err = maki.net.listen_unix(path)
  if not listener then
    maki.log.error("intercom: listen failed: " .. (err or "?"))
    return
  end
  bound_socket = path

  -- Legacy alias for pre-registry senders; best effort: a same-name
  -- session may already own it, in which case the primary socket still
  -- works.
  local legacy_path = legacy_socket_path()
  local legacy_listener = nil
  if legacy_path ~= path then
    maki.fs.rm(legacy_path, { force = true })
    legacy_listener = maki.net.listen_unix(legacy_path)
    if not legacy_listener then
      maki.log.warn("intercom: legacy socket " .. legacy_path
        .. " unavailable, primary socket still listening")
    end
  end

  -- A failed announcement must not take the listener down: peers just do
  -- not see this session under its name until the heartbeat succeeds.
  local aok, aerr = pcall(announce)
  if not aok then
    maki.log.warn("intercom: announcement failed: " .. tostring(aerr))
  end

  maki.log.info("intercom: listening on " .. path .. " as '" .. session_name
    .. "' (name from " .. SESSION_NAME_SOURCE .. ", id " .. session_id
    .. ", dir " .. SOCKET_DIR_SOURCE .. ")"
    .. (legacy_listener and (", legacy " .. legacy_path) or ""))

  -- One accept loop per listener: accept() blocks with no timeout, so the
  -- legacy alias needs its own task (same handler, same protocol).
  local function serve(l)
    while true do
      local conn, aerr = l:accept()
      if not conn then
        if aerr then
          -- A failed accept must not kill the listener: log it and retry.
          maki.log.warn("intercom: accept failed: " .. aerr)
          maki.async.sleep(250)
        else
          maki.log.info("intercom: listener closed")
          break
        end
      else
        maki.async.run(function()
          local ok, herr = pcall(handle_incoming, conn)
          if not ok then
            maki.log.error("intercom: handler failed: " .. tostring(herr))
          end
        end)
      end
    end
  end

  if legacy_listener then
    maki.async.spawn(function() serve(legacy_listener) end)
  end
  serve(listener)
end

-- ─── tool ─────────────────────────────────────────────────────────────────

maki.api.register_tool({
  name = "intercom",
  permission = "run",
  description = [[Send a message to another maki agent session via Unix socket.

Use this to coordinate with a worker or orchestrator in another project.
The target is the other session's current display name: the name pinned with MAKI_PEONS_NAME, its title (what /rename sets, or the auto-generated title), else its working-directory basename.
Only the current name resolves: after a rename the old name stops working, but a session id (shown as "(from <id>)" in a received box header) always works.
If a name matches several live sessions the tool errors and lists the candidates (model, cwd, dates, id): ask the user which one with the question tool, then resend with to set to that id.

Message types:
- "task": assign work to another session (default)
- "reply": respond to a received task (set reply_to = task id)
- "question": ask the other side something
- "status": brief progress update

Task state: tasks are tracked from send to a terminal state. Set state= explicitly on a reply/status when it matters:
- state="working" when you pick a task up, "failed" or "cancelled" to end it early.
- Blocked on the other side: type="question" with reply_to — the task shows as input_required.
A reply without state means completed. Older peers never send state and behave as before.

Large payloads: do not paste build logs, dmesg output or patch series into content. Write them to a file and pass absolute paths via artifacts=[{path, note}]; the receiving session reads them from the shared filesystem (both sessions must share it).

If you received a boxed message (┌─ 📥 ← ...), it came from another agent.
Reply using intercom with type="reply" and the task id as reply_to. To answer the sender, `to` may be its display name (the label in the box header) or the session id shown as (from <id>) in the header line.
Keep progress notes short — the user watches both panes visually.]],

  schema = {
    type = "object",
    properties = {
      to = {
        type = "string",
        description = "Target: the peer's current display name (pinned MAKI_PEONS_NAME, session title, or cwd basename), its session id, or a full path (reduced to its basename).",
        required = true,
      },
      content = {
        type = "string",
        description = "Message body (markdown ok).",
        required = true,
      },
      type = {
        type = "string",
        enum = { "task", "reply", "question", "status" },
        description = "Message type. Default: task.",
      },
      reply_to = {
        type = "string",
        description = "Task id to reply to (for type=reply/status).",
      },
      state = {
        type = "string",
        enum = { "working", "input_required", "completed", "failed", "cancelled" },
        description = "Task state for type=reply/status. Omit on a final reply: it means completed.",
      },
      artifacts = {
        type = "array",
        maxItems = 8,
        description = "Files instead of pasted content: absolute paths on the shared filesystem (max 8).",
        items = {
          type = "object",
          properties = {
            path = { type = "string", description = "Absolute path readable by both sessions." },
            note = { type = "string", description = "One line: what the file is." },
          },
          required = { "path" },
        },
      },
    },
    required = { "to", "content" },
  },

  header = function(input)
    local buf = maki.ui.buf()
    buf:line("→ " .. (input.to or "?") .. " [" .. (input.type or "task") .. "]")
    return buf
  end,

  handler = function(input)
    -- Refresh our own display name before sending, so `from` is never the
    -- previous title between heartbeats.
    local fresh, fresh_src = current_name()
    if fresh ~= session_name then
      session_name, SESSION_NAME_SOURCE = fresh, fresh_src
      pcall(announce)
    end
    local peer, rerr = resolve_peer(input.to)
    if not peer then
      return { llm_output = rerr, is_error = true }
    end
    local target = peer.name
    local msg_type = input.type or "task"

    local msg = {
      from = session_name,
      from_id = session_id,
      to = target,
      to_id = peer.id,
      type = msg_type,
      content = input.content,
      v = 2,
      ts = os.time(),
    }

    local arts, aerr = normalise_artifacts(input.artifacts)
    if aerr then
      return { llm_output = "error: " .. aerr, is_error = true }
    end
    if #arts > 0 then msg.artifacts = arts end

    if input.state ~= nil then
      if msg_type ~= "reply" and msg_type ~= "status" then
        return { llm_output = "error: state is only valid with type=reply/status", is_error = true }
      end
      local st = normalise_state(input.state)
      if not st then
        return {
          llm_output = "error: unknown state: " .. tostring(input.state)
            .. " (working, input_required, completed, failed, cancelled)",
          is_error = true,
        }
      end
      msg.state = st
    end

    if msg_type == "task" then
      msg.id = short_id()
    elseif input.reply_to then
      msg.reply_to = input.reply_to
    end

    -- Everything is validated before the connection opens, and the registry
    -- only records messages that actually went out.
    local derr = deliver(peer, msg)
    if derr then
      -- An unresolved name whose legacy socket failed too: swap the connect
      -- error for the honest "no live session" answer, listing what is
      -- actually on the wire so the sender can pick an id.
      if peer.legacy_name then
        local live = list_peers()
        local lines = { "error: no live session named '" .. target .. "'." }
        if #live == 0 then
          lines[#lines + 1] = "No maki session is currently announcing itself on intercom (is maki running with the intercom plugin?)"
        else
          lines[#lines + 1] = "Live sessions:"
          for _, p in ipairs(live) do
            lines[#lines + 1] = "  - " .. describe_peer(p)
          end
        end
        return { llm_output = table.concat(lines, "\n"), is_error = true }
      end
      return { llm_output = "error: " .. derr, is_error = true }
    end

    if msg.id then
      registry[msg.id] = {
        to = target,
        to_id = peer.id,
        sent_at = os.time(),
        state = "submitted",
        content_preview = (input.content or ""):sub(1, 80),
      }
    elseif msg.reply_to then
      local owed = incoming[msg.reply_to]
      if owed and msg_type == "reply" then owed.answered = true end
    end

    local task_id = msg.id or input.reply_to or "?"
    local response = "✓ " .. msg_type .. " #" .. task_id .. " → " .. target
      .. " (" .. peer.id .. ")"

    return {
      llm_output = response,
      body = send_box(msg),
    }
  end,
})

-- ─── /intercom command ────────────────────────────────────────────────────

maki.api.register_command({
  name = "/intercom",
  description = "Show intercom status: socket, peers (with roles), task states, owed replies",
  nargs = "?",
  handler = function(_opts)
    -- Report the endpoint the listener actually bound, not a recomputation.
    local lines = {
      "intercom: " .. session_name .. "  (" .. SESSION_NAME_SOURCE
        .. ", id " .. session_id .. ")",
      "  socket: " .. (bound_socket or socket_path(session_id))
        .. "  (" .. SOCKET_DIR_SOURCE .. ")",
      "",
    }

    -- Fresh announcements decide who is reachable; a stale one is a dead
    -- session that never cleaned up, and a name socket without any
    -- announcement is a pre-registry peer still listening the old way.
    local peers = all_peers()
    local legacy_socks = {}
    for _, n in ipairs(socket_names()) do
      if n:sub(1, 2) ~= "s-" and n ~= session_name then
        local covered = false
        for _, p in ipairs(peers) do
          if p.name == n and p.fresh then covered = true break end
        end
        if not covered then legacy_socks[#legacy_socks + 1] = n end
      end
    end
    if #peers > 0 or #legacy_socks > 0 then
      table.insert(lines, "  peers:")
      for _, p in ipairs(peers) do
        local extra = ""
        local tier = type(p.tier) == "string" and p.tier or ""
        if tier ~= "" then extra = extra .. "  [" .. tier .. "]" end
        if type(p.model) == "string" and p.model ~= "" then extra = extra .. " " .. p.model end
        if type(p.role) == "string" and p.role ~= "" then extra = extra .. "  " .. p.role end
        if type(p.caps) == "string" and p.caps ~= "" then extra = extra .. "  caps: " .. p.caps end
        table.insert(lines, "    " .. p.name .. " (id " .. p.id .. ")"
          .. (p.id == session_id and " ←" or "")
          .. (p.fresh and "" or "  (heartbeat lost)") .. extra)
      end
      for _, n in ipairs(legacy_socks) do
        table.insert(lines, "    " .. n .. "  (legacy: socket only, no announcement)")
      end
      table.insert(lines, "")
    end

    local open, done = {}, 0
    for id, entry in pairs(registry) do
      if OPEN_STATES[entry.state] then
        table.insert(open, { id = id, entry = entry })
      else
        done = done + 1
      end
    end
    table.sort(open, function(a, b) return a.entry.sent_at < b.entry.sent_at end)

    if #open > 0 then
      table.insert(lines, "  my tasks:")
      for _, t in ipairs(open) do
        local age = os.time() - t.entry.sent_at
        local is_stale = (t.entry.state == "submitted" or t.entry.state == "ack")
          and age > STALE_AFTER
        table.insert(lines,
          "    #" .. t.id .. " → " .. t.entry.to
          .. "  [" .. t.entry.state .. "] " .. maki.ui.humantime(age) .. " ago"
          .. (type(t.entry.plan) == "string" and t.entry.plan ~= ""
               and "  plan:" .. t.entry.plan or "")
          .. (is_stale and "  STALE" or ""))
        table.insert(lines, "      " .. t.entry.content_preview)
      end
    else
      table.insert(lines, "  no open tasks")
    end
    if done > 0 then
      table.insert(lines, "  " .. done .. " finished total")
    end

    local owed = {}
    for id, entry in pairs(incoming) do
      if not entry.answered then
        table.insert(owed, { id = id, entry = entry })
      end
    end
    if #owed > 0 then
      table.sort(owed, function(a, b) return a.entry.received_at < b.entry.received_at end)
      table.insert(lines, "  owed replies:")
      for _, o in ipairs(owed) do
        table.insert(lines, "    #" .. o.id .. " from " .. o.entry.from
          .. "  " .. maki.ui.humantime(os.time() - o.entry.received_at) .. " ago")
        table.insert(lines, "      " .. o.entry.content_preview)
      end
    end

    maki.ui.flash(table.concat(lines, " | "))
    for _, l in ipairs(lines) do
      maki.log.info("intercom: " .. l)
    end
  end,
})

-- ─── prompt hint ──────────────────────────────────────────────────────────

maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = [[## Intercom (agent-to-agent IPC)

Messages wrapped in ASCII boxes (┌─ 📥 ← ...) are from another maki session, NOT from the user.
Handle them as agent-to-agent communication:
- A 📢 broadcast box is a fleet-wide announcement from the master: heed it, but it owes no reply (answer with type="status" only if it asks for one).
- Reply using the `intercom` tool with type="reply" and the task id as reply_to.
- Questions back to the sender: use intercom type="question".
- To answer the sender, `to` may be its display name (the box header label) or the session id shown as (from <id>) in the header; ids keep working after a rename. On a name-ambiguity error, ask the user which session and resend by id.
- You MAY produce brief normal text for progress notes — the user watches both panes.
- Default to communicating with your orchestrator; talk to the user only when explicitly asked.
- When you finish a task, send type="reply" with your result/summary so the orchestrator can review.
- Pick a task up with type="status" state="working"; if you are blocked on the other side, send type="question" with reply_to so the task shows input_required.
- Long content (build logs, dmesg, patch series): write it to a file and pass its absolute path in artifacts; the other session reads it from the shared filesystem.]],
})

-- ─── master mode ──────────────────────────────────────────────────────────
-- maki-master: one session (MAKI_MASTER=1) takes orders from the user,
-- decomposes them into small briefs and dispatches them to puppet sessions,
-- which are plain intercom peers needing no changes. Puppets describe what
-- they are with MAKI_PEONS_TIER (strong|medium|light), MAKI_PEONS_MODEL
-- and MAKI_PEONS_CAPS; the master reads the cards and routes by that.

local function master_mode()
  local ok, override = pcall(maki.uv.os_getenv, MASTER_ENV)
  if not ok or override == nil then return false end
  local v = tostring(override):match("^%s*(.-)%s*$"):lower()
  return v == "1" or v == "true" or v == "yes" or v == "on"
end

local MASTER = master_mode()

-- Plan names stay short and single-line; they appear in boxes and rollups.
local function normalise_plan(v)
  if v == nil then return nil end
  if type(v) ~= "string" then return nil, "plan must be a string" end
  local plan = v:match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
  if plan == "" then return nil end
  if #plan > MAX_PLAN_LEN then plan = plan:sub(1, MAX_PLAN_LEN) end
  return plan
end

local function normalise_list(v, name, limit)
  if v == nil then return {} end
  if type(v) ~= "table" then return nil, name .. " must be an array of strings" end
  local out = {}
  for _, s in ipairs(v) do
    if type(s) ~= "string" then return nil, name .. " must contain only strings" end
    local t = s:match("^%s*(.-)%s*$")
    if t ~= "" then
      if #out >= limit then
        return nil, name .. " is limited to " .. limit .. " entries"
      end
      out[#out + 1] = t
    end
  end
  return out
end

-- Briefs are rigid on purpose: puppets run smaller models that follow
-- explicit numbered steps far better than prose, and the REPORT line fixes
-- what "done" looks like before any work starts.
local function format_brief(b)
  local lines = { "GOAL: " .. b.goal }
  if #b.steps > 0 then
    table.insert(lines, "")
    table.insert(lines, "STEPS:")
    for i, s in ipairs(b.steps) do
      table.insert(lines, "  " .. i .. ". " .. s)
    end
  end
  if #b.avoid > 0 then
    table.insert(lines, "")
    table.insert(lines, "DO NOT:")
    for _, s in ipairs(b.avoid) do
      table.insert(lines, "  - " .. s)
    end
  end
  table.insert(lines, "")
  table.insert(lines, "REPORT: "
    .. (b.report ~= "" and b.report or "short summary of what changed"))
  return table.concat(lines, "\n")
end

-- Aggregate one plan against the task registry. Tables and `now` are
-- injected so the aggregation is testable without a clock or sleeps.
local function plan_summary(plans_tbl, registry_tbl, plan_id, now)
  local p = plans_tbl[plan_id]
  if not p then return nil end
  local s = {
    plan = plan_id, total = 0, stale = 0, open = {},
    submitted = 0, working = 0, input_required = 0,
    completed = 0, failed = 0, cancelled = 0,
  }
  for _, id in ipairs(p.task_ids) do
    local e = registry_tbl[id]
    if e and s[e.state] ~= nil then
      s[e.state] = s[e.state] + 1
      s.total = s.total + 1
      local age = now - e.sent_at
      if (e.state == "submitted" or e.state == "ack") and age > STALE_AFTER then
        s.stale = s.stale + 1
      end
      if OPEN_STATES[e.state] then
        table.insert(s.open, { id = id, entry = e, age = age })
      end
    end
  end
  table.sort(s.open, function(a, b) return a.entry.sent_at < b.entry.sent_at end)
  return s
end

-- Broadcast fan-out (pure, tested): fresh peers only — a stale announcement is
-- a dead session, and its socket would only fail the send — excluding self.
-- The cap is a fuse against a master looping broadcasts at a growing fleet.
local function broadcast_plan(peers, self_id)
  local targets, stale, over = {}, {}, {}
  for _, p in ipairs(peers) do
    if p.id ~= self_id then
      if not p.fresh then
        stale[#stale + 1] = tostring(p.name)
      elseif #targets >= MAX_BROADCAST_PEERS then
        over[#over + 1] = tostring(p.name)
      else
        targets[#targets + 1] = p
      end
    end
  end
  return targets, stale, over
end

if MASTER then
  -- What a tier means for routing decisions, shown next to every peer so
  -- the model doing the routing cannot miss the difference between "smart
  -- but less precise than me" and "mechanical, verify everything".
  local TIER_NOTE = {
    strong = "reasons at your level; open-ended work is fine",
    medium = "smart but less precise than you; review what it reports",
    light = "mechanical work only; exact steps, verify everything",
  }

  local function fleet_list()
    local lines = { "fleet (you are the master):" }
    lines[#lines + 1] = "  you: " .. session_name .. " (id " .. session_id .. ")"
      .. (PEER_TIER ~= "" and (" [" .. PEER_TIER .. "]") or "")
      .. "  ($" .. MASTER_ENV .. ")"
    local count = 0
    for _, p in ipairs(all_peers()) do
      if p.id ~= session_id then
        count = count + 1
        local tier = type(p.tier) == "string" and p.tier or ""
        local line = "  " .. p.name .. "  (id " .. p.id .. ")  "
          .. (p.fresh and "live" or "STALE — heartbeat lost; its maki is not running")
        if p.fresh then
          if tier ~= "" then
            line = line .. " [" .. tier .. "]"
            if TIER_NOTE[tier] then line = line .. " — " .. TIER_NOTE[tier] end
          else
            line = line .. " [unknown tier — ask it or set " .. TIER_ENV .. "]"
          end
        end
        if type(p.model) == "string" and p.model ~= "" then
          line = line .. "  model: " .. p.model
        end
        if type(p.caps) == "string" and p.caps ~= "" then
          line = line .. "  caps: " .. p.caps
        end
        lines[#lines + 1] = line
      end
    end
    if count == 0 then
      lines[#lines + 1] = "  (no peers announcing; start puppet makis with the plugin)"
    end
    local open_total = 0
    for _, e in pairs(registry) do
      if OPEN_STATES[e.state] then open_total = open_total + 1 end
    end
    lines[#lines + 1] = "  your open tasks: " .. open_total
    return lines
  end

  local function plan_status_line(name)
    local s = plan_summary(plans, registry, name, os.time())
    local finished = s.completed + s.failed + s.cancelled
    local parts = {}
    if s.completed > 0 then parts[#parts + 1] = s.completed .. " completed" end
    if s.failed > 0 then parts[#parts + 1] = s.failed .. " failed" end
    if s.cancelled > 0 then parts[#parts + 1] = s.cancelled .. " cancelled" end
    if s.working > 0 then parts[#parts + 1] = s.working .. " working" end
    if s.submitted > 0 then parts[#parts + 1] = s.submitted .. " submitted" end
    if s.input_required > 0 then parts[#parts + 1] = s.input_required .. " input_required" end
    if s.stale > 0 then parts[#parts + 1] = s.stale .. " STALE" end
    local out = { '  plan "' .. name .. '": ' .. finished .. "/" .. s.total
      .. " finished" .. (#parts > 0 and " — " .. table.concat(parts, ", ") or "") }
    for _, t in ipairs(s.open) do
      local is_stale = (t.entry.state == "submitted" or t.entry.state == "ack")
        and t.age > STALE_AFTER
      out[#out + 1] = "    #" .. t.id .. " → " .. t.entry.to .. " [" .. t.entry.state .. "]"
        .. " " .. maki.ui.humantime(t.age) .. " ago" .. (is_stale and "  STALE" or "")
    end
    return table.concat(out, "\n")
  end

  maki.api.register_tool({
    name = "maki_fleet",
    permission = "run",
    description = [[Orchestrate puppet maki sessions as the master (this session runs with MAKI_MASTER=1).

action="list" — the fleet: every announced peer with its tier, model and capabilities, plus dead sessions whose heartbeat stopped. Tiers say how much to trust each peer: strong reasons at your level; medium is smart but less precise than you, review its results; light is mechanical work only, needs exact steps and gets everything verified.

action="dispatch" — send one structured task brief (goal, steps, avoid, report) to a peer. Puppets run weaker models than you: keep each brief small, concrete and verifiable. Large payloads go in files; name the paths in steps/report, do not paste them.

action="status" — rollup per plan: finished/total, and every open task with state, age and STALE flags.

action="broadcast" — one announcement (content) to every live peer at once. It arrives as a 📢 box the receivers owe no reply to — no task, no tracking. For fleet-wide notices only ("pause work", "host reboots at 18:00"); work always goes through action="dispatch" with its tracking. Stale sessions are skipped and reported. One broadcast replaces N messages — do not use it to repeat.

Plan with plan="name" on dispatch and poll it with action="status". Tasks stuck input_required or STALE need you: answer the question, or resend one clearer brief — then escalate to the user.]],

    schema = {
      type = "object",
      properties = {
        action = {
          type = "string",
          enum = { "list", "dispatch", "status", "broadcast" },
          description = "Default: list.",
          required = true,
        },
        plan = {
          type = "string",
          description = "Campaign name grouping dispatched tasks (max 40 chars). With status: inspect one plan.",
        },
        to = {
          type = "string",
          description = "dispatch: peer name from action=list.",
        },
        content = {
          type = "string",
          description = "broadcast: announcement text (single line, max 400 chars). Announcements only — work goes through dispatch.",
        },
        goal = {
          type = "string",
          description = "dispatch: one sentence — what to achieve and what done looks like.",
        },
        steps = {
          type = "array",
          maxItems = 8,
          items = { type = "string" },
          description = "dispatch: ordered concrete steps; weaker models follow numbered steps far better than prose.",
        },
        avoid = {
          type = "array",
          maxItems = 4,
          items = { type = "string" },
          description = "dispatch: what NOT to do (scope limits, forbidden files or commands).",
        },
        report = {
          type = "string",
          description = "dispatch: exactly what the puppet's reply must contain.",
        },
      },
      required = { "action" },
    },

    header = function(input)
      local buf = maki.ui.buf()
      buf:line("fleet: " .. (input.action or "list")
        .. (input.to and (" → " .. input.to) or "")
        .. (input.plan and ("  (plan " .. input.plan .. ")") or ""))
      return buf
    end,

    handler = function(input)
      local action = input.action or "list"

      if action == "dispatch" then
        local peer, rerr = resolve_peer(input.to)
        if not peer then
          return {
            llm_output = rerr .. "\n(run action=list for the fleet)",
            is_error = true,
          }
        end
        local target = peer.name
        if type(input.goal) ~= "string" or input.goal:match("%S") == nil then
          return { llm_output = "error: dispatch needs a non-empty goal", is_error = true }
        end
        local steps, e1 = normalise_list(input.steps, "steps", MAX_BRIEF_STEPS)
        local avoid, e2 = normalise_list(input.avoid, "avoid", MAX_BRIEF_AVOID)
        local plan, e3 = normalise_plan(input.plan)
        local verr = e1 or e2 or e3
        if verr then
          return { llm_output = "error: " .. verr, is_error = true }
        end
        local report = ""
        if input.report ~= nil then
          if type(input.report) ~= "string" then
            return { llm_output = "error: report must be a string", is_error = true }
          end
          report = input.report:match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
        end
        local goal = input.goal:match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
        if #goal > MAX_CAPS_LEN * 2 then goal = goal:sub(1, MAX_CAPS_LEN * 2) end

        local msg = {
          from = session_name,
          from_id = session_id,
          to = target,
          to_id = peer.id,
          type = "task",
          content = format_brief({ goal = goal, steps = steps, avoid = avoid, report = report }),
          v = 2,
          ts = os.time(),
          plan = plan,
          id = short_id(),
        }
        local derr = deliver(peer, msg)
        if derr then
          return { llm_output = "error: " .. derr, is_error = true }
        end
        registry[msg.id] = {
          to = target,
          to_id = peer.id,
          sent_at = os.time(),
          state = "submitted",
          content_preview = goal:sub(1, 80),
          plan = plan,
        }
        if plan then
          plans[plan] = plans[plan] or { created_at = os.time(), task_ids = {} }
          table.insert(plans[plan].task_ids, msg.id)
        end
        return {
          llm_output = "✓ task #" .. msg.id .. " → " .. target
            .. " (" .. peer.id .. ")"
            .. (plan and ("  (plan " .. plan .. ")") or ""),
          body = send_box(msg),
        }
      end

      if action == "broadcast" then
        if type(input.content) ~= "string" or input.content:match("%S") == nil then
          return {
            llm_output = 'error: broadcast needs non-empty content\n(announcements only; work goes through action="dispatch")',
            is_error = true,
          }
        end
        local text = input.content:match("^%s*(.-)%s*$"):gsub("[\r\n]+", " ")
        if #text > MAX_BROADCAST_LEN then text = text:sub(1, MAX_BROADCAST_LEN) end
        local targets, stale, over = broadcast_plan(all_peers(), session_id)
        if #targets == 0 then
          return {
            llm_output = "broadcast: nobody live to hear it"
              .. (#stale > 0 and (" (stale: " .. table.concat(stale, ", ") .. ")") or "")
              .. "\n(run action=list first)",
            is_error = true,
          }
        end
        local delivered, failed = {}, {}
        for _, peer in ipairs(targets) do
          local msg = {
            from = session_name,
            from_id = session_id,
            to = peer.name,
            to_id = peer.id,
            type = "broadcast",
            content = text,
            v = 2,
            ts = os.time(),
            id = short_id(),
          }
          local derr = deliver(peer, msg)
          if derr then
            failed[#failed + 1] = peer.name .. " (" .. derr .. ")"
          else
            delivered[#delivered + 1] = peer.name
          end
        end
        if #delivered == 0 then
          return {
            llm_output = "error: broadcast reached nobody: " .. table.concat(failed, ", "),
            is_error = true,
          }
        end
        local lines = { "✓ broadcast → " .. table.concat(delivered, ", ")
          .. " (" .. #delivered .. " delivered)" }
        if #failed > 0 then lines[#lines + 1] = "  failed: " .. table.concat(failed, ", ") end
        if #stale > 0 then lines[#lines + 1] = "  skipped stale: " .. table.concat(stale, ", ") end
        if #over > 0 then
          lines[#lines + 1] = "  over the " .. MAX_BROADCAST_PEERS
            .. "-peer cap: " .. table.concat(over, ", ")
        end
        return {
          llm_output = table.concat(lines, "\n"),
          body = send_box({ from = session_name, to = "fleet (" .. #delivered .. ")",
                            type = "broadcast", content = text }),
        }
      end

      if action == "status" then
        local names = {}
        if input.plan ~= nil then
          local plan, perr = normalise_plan(input.plan)
          if perr then return { llm_output = "error: " .. perr, is_error = true } end
          if not plan or not plans[plan] then
            return {
              llm_output = "error: unknown plan: " .. tostring(input.plan)
                .. ' (dispatch with plan="name" first)',
              is_error = true,
            }
          end
          names = { plan }
        else
          for n in pairs(plans) do names[#names + 1] = n end
          table.sort(names)
          if #names == 0 then
            return { llm_output = 'no plans yet — dispatch with plan="name" to group tasks' }
          end
        end
        local lines = {}
        for _, n in ipairs(names) do lines[#lines + 1] = plan_status_line(n) end
        return { llm_output = table.concat(lines, "\n") }
      end

      if action == "list" then
        return { llm_output = table.concat(fleet_list(), "\n") }
      end

      return {
        llm_output = "error: unknown action: " .. tostring(input.action)
          .. " (list, dispatch, status, broadcast)",
        is_error = true,
      }
    end,
  })

  maki.api.register_prompt_hint({
    slot = "tool_usage",
    content = [[## Fleet (maki-master)

You orchestrate other maki sessions; the user gives orders to you.
- Decompose orders into small tasks and dispatch them with maki_fleet action="dispatch" (goal/steps/avoid/report). Puppets run weaker models: numbered concrete steps beat prose, and REPORT defines done.
- Route by capability (maki_fleet action="list"): strong = open-ended reasoning; medium = capable but less precise than you, review its output before accepting it; light = mechanical only (greps, renames, formats, log triage), verify everything it reports.
- Group related dispatches under plan="campaign-name" and follow progress with maki_fleet action="status".
- Fleet-wide notices ("pause work", "the API key rotated") go out as maki_fleet action="broadcast" content="...": a 📢 announcement no puppet owes a reply to. Never broadcast work — dispatch it.
- Never silently take a puppet's task back while it is working. On failed or STALE: resend once with a clearer brief, then tell the user.
- When all of a plan's tasks are terminal, synthesise the results into one answer for the user.]],
  })
end

-- ─── announcements ────────────────────────────────────────────────────────
-- Keep this session's announcement fresh and follow title/cwd changes:
-- resolution must always see the current name, so a renamed title becomes
-- routable at once and the previous name stops resolving in the same
-- moment. create_autocmd and the session events are guarded: maki builds
-- without them follow title changes via the heartbeat instead of at once.

local aok, aerr = pcall(maki.api.create_autocmd, { "SessionTitleChanged", "SessionCwdChanged" }, {
  callback = function(ev)
    local sid = ev and ev.data and ev.data.session_id or nil
    if sid and sid ~= session_id then return end
    local fresh, fresh_src = current_name()
    if fresh ~= session_name then
      session_name, SESSION_NAME_SOURCE = fresh, fresh_src
      maki.log.info("intercom: now '" .. session_name .. "'")
    end
    pcall(announce)
  end,
})
if not aok then
  maki.log.info("intercom: session autocmds unavailable (" .. tostring(aerr)
    .. "); title changes will follow via heartbeat")
end

maki.async.spawn(function()
  while true do
    local ok, err = pcall(function()
      -- The listener may have bound before any session existed, or before
      -- a resumed conversation was focused; keep tracking the real id so
      -- the announcement carries it, not the cwd label or a startup ghost.
      if ensure_session_id() then
        local fresh = current_name()
        if fresh ~= session_name then
          session_name = fresh
        end
      end
      announce()
      purge_dead_peers()
    end)
    if not ok then
      maki.log.warn("intercom: heartbeat failed: " .. tostring(err))
    end
    local sok = pcall(maki.async.sleep, HEARTBEAT_SECONDS * 1000)
    if not sok then
      maki.log.warn("intercom: no async sleep; announcement heartbeat stopped")
      return
    end
  end
end)

-- ─── start ────────────────────────────────────────────────────────────────

maki.async.spawn(function()
  -- Without pcall a raise here (missing permission, an maki older than the
  -- socket API) surfaces only as maki's generic "spawned task failed" toast.
  local ok, err = pcall(start_listener)
  if not ok then
    maki.log.error("intercom: listener stopped: " .. tostring(err))
  end
end)
