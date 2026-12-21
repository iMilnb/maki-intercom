-- Standalone test for the peer registry in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua5.4 tests/registry.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("local function peer_role", 1, true), "peer_role marker missing")
local stop = assert(src:find("-- ─── incoming handler", start, true), "incoming handler marker missing")
local code = src:sub(start, stop - 1)

-- The registry section lives inside one file; everything it calls from
-- outside the slice arrives as globals, like the plugin's own locals.
SOCKET_DIR = "/shared/intercom"
PEERS_DIR_NAME = "peers"
PEER_TTL_SECONDS = 30
PEER_GONE_SECONDS = 3 * 3600
MAX_ROLE_LEN = 80
MAX_CAPS_LEN = 120
MAX_MODEL_LEN = 64
-- These constants live above the slice; in the loaded chunk they resolve
-- as globals, exactly like the plugin's own upvalues.
ROLE_ENV = "MAKI_PEONS_ROLE"
TIER_ENV = "MAKI_PEONS_TIER"
CAPS_ENV = "MAKI_PEONS_CAPS"
MODEL_ENV = "MAKI_PEONS_MODEL"
ROLE_ENV_LEGACY = "MAKI_INTERCOM_ROLE"
TIER_ENV_LEGACY = "MAKI_INTERCOM_TIER"
CAPS_ENV_LEGACY = "MAKI_INTERCOM_CAPS"
MODEL_ENV_LEGACY = "MAKI_INTERCOM_MODEL"

-- env_get lives above the slice too; load the real one so the fallback
-- logic under test is the plugin's, not a re-implementation.
local gstart = assert(src:find("local warned_legacy", 1, true), "env_get marker missing")
local gstop = assert(src:find("\nlocal function short_id", 1, true), "short_id marker missing")
env_get = assert(load(src:sub(gstart, gstop - 1) .. "\nreturn env_get", "env_get"))()

local ROLE, ROLE_LEGACY, TIER, CAPS, MODEL, DENY_ENV
local FILES                                -- path -> content
local WRITE_PATH, WRITE_CONTENT
local SNAP, SID = { model = "qwen-auto", cwd = "/work/proj", updated_at = 1 }, "own-id"
local NOW = os.time()
local warns = 0

-- "type:value" lines: flat scalar round-trip, no real JSON needed. Values
-- with newlines do not occur in announcements (every field is folded).
local function encode(t)
  local parts = {}
  for k, v in pairs(t) do
    parts[#parts + 1] = k .. "=" .. type(v) .. ":" .. tostring(v)
  end
  table.sort(parts)
  return table.concat(parts, "\n")
end
local function decode(s)
  if type(s) ~= "string" or s:find("=", 1, true) == nil then return nil end
  local t = {}
  for line in s:gmatch("[^\n]+") do
    local k, ty, v = line:match("^([^=]+)=([%a]+):(.*)$")
    if not k then return nil end
    if ty == "number" then v = tonumber(v)
    elseif ty == "boolean" then v = (v == "true") end
    t[k] = v
  end
  return t
end

local RM_PATHS = {}
local MKDIR_FAIL = false

maki = {
  uv = {
    os_getenv = function(name)
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      if name == "MAKI_PEONS_ROLE" then return ROLE end
      if name == "MAKI_PEONS_TIER" then return TIER end
      if name == "MAKI_PEONS_CAPS" then return CAPS end
      if name == "MAKI_PEONS_MODEL" then return MODEL end
      if name == "MAKI_INTERCOM_ROLE" then return ROLE_LEGACY end
      return nil
    end,
    cwd = function() return "/work/proj" end,
  },
  fs = {
    atomic_write = function(path, content) WRITE_PATH, WRITE_CONTENT = path, content; return true end,
    mkdir = function()
      if MKDIR_FAIL then return nil, "permission denied" end
      return true
    end,
    dir = function(dir)
      local out = {}
      for path in pairs(FILES or {}) do
        if path:sub(1, #dir + 1) == dir .. "/" and not path:sub(#dir + 2):find("/") then
          out[#out + 1] = path:sub(#dir + 2)
        end
      end
      table.sort(out)
      -- maki.fs.dir may hand back {name, type} pairs; exercise both shapes.
      if out[1] then out[1] = { out[1], "file" } end
      return out
    end,
    read = function(path) return (FILES or {})[path] end,
    rm = function(path) RM_PATHS[#RM_PATHS + 1] = path; return true end,
    basename = function(p) return p:match("([^/]+)$") end,
  },
  session = {
    read = function() return SNAP end,
    current = function() return SID end,
  },
  json = { encode = encode, decode = decode },
  log = { warn = function() warns = warns + 1 end, info = function() end },
}

function cwd_basename() return "proj" end
function valid_peer_name(name)
  if type(name) ~= "string" or name == "" or name == "." or name == ".." then return false end
  if name:find("[/\\]") or name:find("\0") then return false end
  return true
end
function current_name(snap)
  local title = snap and snap.title
  if type(title) == "string" and title ~= "" and title ~= "New session" then
    return title, "title"
  end
  return "proj", "cwd"
end
local socket_path = function(sid) return SOCKET_DIR .. "/s-" .. sid .. ".sock" end
_G.socket_path = socket_path

-- Section-level state the plugin declares above the slice.
session_id, session_name, bound_socket = "own-id", "own", nil

local peer_role, peer_tier, peer_caps, peer_model, own_snapshot, announce,
      all_peers, list_peers, resolve_peer, ensure_session_id, purge_dead_peers =
  assert(load(code .. [[
return peer_role, peer_tier, peer_caps, peer_model, own_snapshot, announce,
       all_peers, list_peers, resolve_peer, ensure_session_id, purge_dead_peers]], "registry"))()

local failed = 0
local function check(ok, desc)
  if ok then print("OK   " .. desc) else failed = failed + 1; print("FAIL " .. desc) end
end

-- Capability env fields.
ROLE = "  owns kernel/sched\n and RCU stalls  "
check(peer_role() == "owns kernel/sched  and RCU stalls", "role trimmed and folded")
ROLE, ROLE_LEGACY = nil, "from-legacy"
check(peer_role() == "from-legacy", "legacy MAKI_INTERCOM_ROLE still read")
ROLE_LEGACY = nil
ROLE = string.rep("r", MAX_ROLE_LEN + 50)
check(#peer_role() == MAX_ROLE_LEN, "role truncated")
ROLE = nil
TIER = "  Medium "; check(peer_tier() == "medium", "tier trimmed and lowercased")
warns = 0; TIER = "iq4-xs"
check(peer_tier() == "" and warns == 1, "unknown tier warned away")
TIER = nil
CAPS = " build,qemu "; check(peer_caps() == "build,qemu", "caps trimmed")
CAPS = nil
MODEL = " UD-IQ4_XS "; check(peer_model() == "UD-IQ4_XS", "model trimmed")
MODEL = nil

-- Own announcement: env model wins, snapshot model fills in, socket is the
-- bound path once there is one.
local snap = own_snapshot()
check(snap.id == "own-id" and snap.name == "own", "announcement carries id and display name")
check(snap.model == "qwen-auto", "model falls back to the session snapshot")
check(snap.socket == "/shared/intercom/s-own-id.sock", "socket is the id path before bind")
MODEL = "manual-model"; bound_socket = "/shared/intercom/s-cwd-proj.sock"
snap = own_snapshot()
check(snap.model == "manual-model", "env model overrides the snapshot")
check(snap.socket == "/shared/intercom/s-cwd-proj.sock", "announced socket is the bound path")
MODEL, bound_socket = nil, nil

-- announce() writes peers/<id>.json with the capability fields.
TIER, CAPS, ROLE = "light", "grep,log", "grunt"
announce()
check(WRITE_PATH == "/shared/intercom/peers/own-id.json", "announce targets the peers dir")
local written = decode(WRITE_CONTENT)
check(written and written.tier == "light" and written.caps == "grep,log" and written.role == "grunt",
  "announcement carries role, tier and caps")
TIER, CAPS, ROLE = nil, nil, nil

-- Regression: maki.fs.mkdir/atomic_write return `true` on success — announce
-- must not mistake that for an error (concatenating the `true` once killed
-- every announce, stopping the heartbeat and taking the listener down), and
-- must still skip cleanly when one really fails.
WRITE_PATH, MKDIR_FAIL = nil, true
announce()
check(WRITE_PATH == nil, "announce skips cleanly when mkdir fails")
MKDIR_FAIL = false
announce()
check(WRITE_PATH == "/shared/intercom/peers/own-id.json", "announce writes on success (true)")

-- all_peers: fresh flag by TTL, malformed skipped, both dir entry shapes.
local dir = SOCKET_DIR .. "/peers"
FILES = {
  [dir .. "/id-a.json"] = encode({ id = "id-a", name = "iq4", ts = NOW }),
  [dir .. "/id-old.json"] = encode({ id = "id-old", name = "ghost", ts = NOW - 120 }),
  [dir .. "/broken.json"] = "not an announcement",
}
local peers = all_peers()
check(#peers == 2, "malformed announcement skipped, others kept")
local fresh = list_peers()
check(#fresh == 1 and fresh[1].name == "iq4", "only fresh announcements resolve as live")

-- resolve_peer: unique name, ambiguity, legacy probes, validation.
local p = resolve_peer("iq4")
check(p and p.id == "id-a", "unique name resolves to the peer")
local ghost = resolve_peer("ghost")
check(ghost and ghost.legacy_name == "ghost", "stale peer's name falls to the legacy probe")
FILES[dir .. "/id-b.json"] = encode({ id = "id-b", name = "iq4", ts = NOW })
local res, err = resolve_peer("iq4")
check(res == nil and err:find("matches 2", 1, true) and err:find("id-a", 1, true)
  and err:find("id-b", 1, true), "ambiguous name errors with both candidates")
local legacy = resolve_peer("web")
check(legacy and legacy.legacy_name == "web" and legacy.id == "legacy-web",
  "unknown plain name falls back to the legacy probe")
local shaped = resolve_peer("session-018f2b3c4d5e6f7089ab")
check(shaped and shaped.legacy_id and not shaped.legacy_name,
  "id-shaped unknown goes straight to a direct socket probe")
check(resolve_peer("../x") == nil, "traversal target refused")
check(resolve_peer(42) == nil, "non-string target refused")
local viapath = resolve_peer("/home/dev/web")
check(viapath and viapath.legacy_name == "web", "full path reduces to the name")
FILES = nil

-- ensure_session_id adopts the real id when the load ran without a session.
session_id, session_name = "cwd-proj", "proj"
SID = "s-real-1"
SNAP = { title = "maki-worker", model = "x" }
local ok = ensure_session_id()
check(ok and session_id == "s-real-1" and session_name == "maki-worker",
  "the real session id and title are adopted on bind")
check(ensure_session_id() == true and session_id == "s-real-1", "stable id: no-op")
SID = nil
session_id = "cwd-proj"
check(ensure_session_id() == false and session_id == "cwd-proj",
  "still headless: the cwd label is kept and bind may retry")

-- A process that resumed an old conversation learns the fresh startup id
-- first; the session actually focused is the resumed one. The heartbeat
-- must follow the drift and drop the now-ghost peer file, or the fleet
-- keeps a duplicate routable entry reading an empty snapshot (model "").
session_id, session_name = "s-boot", "booty"
SID = "s-resumed"
SNAP = { title = "resumed-worker", model = "m2" }
RM_PATHS = {}
check(ensure_session_id() and session_id == "s-resumed" and session_name == "resumed-worker",
  "session id drift after resume is adopted")
check(RM_PATHS[1] == "/shared/intercom/peers/s-boot.json", "ghost peer file removed on adoption")
RM_PATHS = {}
SID = "s-resumed"
check(ensure_session_id() and #RM_PATHS == 0, "no change: no removal, no churn")
local drifted = own_snapshot()
check(drifted.id == "s-resumed" and drifted.model == "m2", "snapshot reads follow the adopted id")

-- purge_dead_peers: days-old junk goes, a recent death stays listed as
-- STALE, and anything unreadable is left alone rather than guessed at.
session_id = "cwd-proj"
FILES = {
  [dir .. "/old.json"] = encode({ id = "old", name = "gone", ts = NOW - 4 * 3600 }),
  [dir .. "/recent.json"] = encode({ id = "recent", name = "died", ts = NOW - 120 }),
  [dir .. "/broken.json"] = "not an announcement",
}
RM_PATHS = {}
purge_dead_peers()
check(#RM_PATHS == 1 and RM_PATHS[1] == dir .. "/old.json",
  "purge deletes only long-dead announcements")
FILES = nil

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all registry cases pass")
