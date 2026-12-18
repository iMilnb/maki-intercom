-- Standalone test for peer cards in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/peer_card.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("local function peer_role", 1, true), "peer_role marker missing")
local stop = assert(src:find("-- ─── incoming handler", start, true), "incoming handler marker missing")
local code = src:sub(start, stop - 1)

-- The card section sits inside one file; the constants and the name/cwd
-- helpers it calls arrive as globals in the loaded chunk, exactly like the
-- plugin resolves them as upvalues.
ROLE_ENV = "MAKI_INTERCOM_ROLE"
MAX_ROLE_LEN = 80
SOCKET_DIR = "/shared/intercom"
PEER_NAME = "sched"

local ENV, DENY_ENV, CWD, CARDS, FILES
maki = {
  uv = {
    os_getenv = function()
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      return ENV
    end,
    cwd = function() return CWD end,
  },
  fs = {
    atomic_write = function(path, content)
      WRITE_PATH, WRITE_CONTENT = path, content
      return nil
    end,
    dir = function() return FILES end,
    read = function(path)
      local key = path:match("/([^/]+)%.card%.json$")
      return CARDS[key]
    end,
  },
  -- The stub stands in for real JSON: card bodies are written as "json(<name>)"
  -- and "broken" decodes to nothing.
  json = {
    encode = function(t) return "json(" .. tostring(t.name) .. ")" end,
    decode = function(s)
      if s == "broken" then return nil end
      return { role = "stub" }
    end,
  },
}

-- Not part of the extracted range; defined here as the plugin's own versions
-- would be at runtime.
function cwd_basename()
  if type(CWD) ~= "string" or CWD == "" then return "unknown" end
  return CWD:match("([^/]+)$")
end
function valid_peer_name(name)
  if type(name) ~= "string" or name == "" or name == "." or name == ".." then return false end
  if name:find("[/\\]") or name:find("\0") then return false end
  return true
end
local socket_path = function(name) return SOCKET_DIR .. "/" .. name .. ".sock" end
_G.socket_path = socket_path

local peer_role, card_path, card_table, write_card, read_cards =
  assert(load(code .. [[
return peer_role, card_path, card_table, write_card, read_cards]], "cards"))()

local failed = 0
local function check(ok, desc)
  if ok then print("OK   " .. desc) else failed = failed + 1; print("FAIL " .. desc) end
end

-- Roles: absent, trimmed, one line, truncated, denied permission.
ENV, DENY_ENV = nil, false
check(peer_role() == "", "unset role is empty")
ENV = "  owns kernel/sched\n and RCU stalls  "
check(peer_role() == "owns kernel/sched  and RCU stalls", "role trimmed and folded to one line")
ENV = string.rep("r", MAX_ROLE_LEN + 50)
check(#peer_role() == MAX_ROLE_LEN, "role truncated to the limit")
ENV, DENY_ENV = "anything", true
check(peer_role() == "", "ungranted env degrades to empty")
ENV, DENY_ENV = nil, false

-- Card name/path follow the peer, never the cwd basename.
check(card_path("sched") == "/shared/intercom/sched.card.json", "card path sits beside the socket")

local card = card_table()
check(card.name == "sched" and card.project == "unknown", "card marks an unreadable cwd as unknown")
check(card.cwd == nil, "card omits cwd when it cannot be read")
CWD = "/home/dev/linux-sched"
card = card_table()
check(card.project == "linux-sched" and card.cwd == CWD, "card carries cwd and project")
check(card.socket == "/shared/intercom/sched.sock", "card socket matches the listener path")
check(type(card.started_at) == "number", "card carries a start timestamp")

-- Writing the card reaches the right path.
check(write_card() == nil and WRITE_PATH == "/shared/intercom/sched.card.json", "write_card targets the card path")

-- Reading cards: valid cards decode, broken and malformed files are skipped,
-- `live` mirrors the sockets so callers can spot stale cards.
-- ".card.json" has an empty peer name: it must be skipped, not indexed by "".
FILES = { "sched.card.json", "broken.card.json", "sub.card.json", ".card.json" }
CARDS = { sched = "ok", broken = "broken", sub = "ok" }
local cards, live = read_cards({ "qemu" })
check(cards.sched and not cards.broken, "valid card decodes, broken one skipped")
check(cards[""] == nil, "empty peer name skipped")
check(cards.sub ~= nil, "plain peer name accepted")
check(live.qemu == true and live.sched == nil, "live map reflects sockets")

-- An empty directory must not raise.
FILES = nil
cards = read_cards({})
check(next(cards) == nil, "no cards is an empty result")

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all peer card cases built as documented")
