-- Standalone test for display-name and session-id resolution in
-- plugin/intercom.lua. Needs only Lua 5.4+ (no maki):
-- run `lua5.4 tests/naming.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

-- The constants, short_id, cwd_basename, valid_peer_name, current_name and
-- stable_id sit next to each other at the top of the file; everything from
-- socket_dir() on is unrelated.
local start = assert(src:find("local SOCKET_DIR_NAME", 1, true), "constants marker missing")
local stop = assert(src:find("-- Returns the directory", start, true), "socket_dir end marker missing")
local code = src:sub(start, stop - 1)

local NAME, NAME_LEGACY, SNAP, SID, CWD, BASENAME, DENY_ENV
local warns = {}

maki = {
  uv = {
    os_getenv = function(name)
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      if name == "MAKI_PEONS_NAME" then return NAME end
      if name == "MAKI_INTERCOM_NAME" then return NAME_LEGACY end
      return nil
    end,
    cwd = function() return CWD end,
    gettimeofday = function() return 1700000000, 0 end,
  },
  fs = {
    basename = function(path)
      if type(path) ~= "string" then
        error("fs.basename: expected a string, got " .. type(path))
      end
      return BASENAME
    end,
  },
  session = {
    read = function()
      if SNAP == "RAISE" then error("session.read: unsupported") end
      return SNAP
    end,
    current = function() return SID end,
  },
  log = { warn = function(msg) warns[#warns + 1] = msg end },
}

local current_name, valid_peer_name, stable_id =
  assert(load(code .. [[
return current_name, valid_peer_name, stable_id]], "naming"))()

local failed = 0
local function check(ok, desc)
  if ok then print("OK   " .. desc) else failed = failed + 1; print("FAIL " .. desc) end
end

CWD, BASENAME, DENY_ENV = "/work", "work", false

-- Pin beats title beats cwd; the labels say which rule produced the name.
NAME, SNAP, SID = "orchestrator", { title = "maki-chief" }, "s-1"
local name, source = current_name()
check(name == "orchestrator" and source == "$MAKI_PEONS_NAME", "pin wins over title")
NAME = "  worker-2  "
check((current_name()) == "worker-2", "pin is trimmed")
NAME, NAME_LEGACY, warns = nil, "legacy-pin", {}
name, source = current_name()
check(name == "legacy-pin" and source == "$MAKI_PEONS_NAME",
  "legacy MAKI_INTERCOM_NAME still pins")
check(#warns == 1 and warns[1]:find("deprecated", 1, true), "legacy name warns once")
NAME_LEGACY = nil
NAME, warns = "a/b", {}
name, source = current_name()
check(name == "maki-chief" and source == "title" and #warns == 1,
  "bad pin warns and falls through to title")
NAME, SNAP = nil, { title = "maki-worker" }
name, source = current_name()
check(name == "maki-worker" and source == "title", "title wins over cwd basename")
SNAP = { title = "New session" }
name, source = current_name()
check(name == "work" and source == "cwd", "default title keeps the cwd basename")
SNAP = nil
check(current_name() == "work", "titleless snapshot uses the cwd basename")
SNAP = "RAISE"
check(current_name() == "work", "session.read missing just skips the title")
SNAP = { title = "bisect\n  rcu" }
name = current_name()
check(name == "bisect rcu", "title folded to one line")
SNAP = { title = "fix/auth bug" }
warns = {}
name, source = current_name()
check(name == "work" and source == "cwd" and #warns == 1,
  "title with a separator is warned away")
SNAP = { title = "New session" }

-- An unreadable cwd must not take the plugin down at load.
CWD, BASENAME = nil, nil
check(current_name() == "unknown", "nil cwd resolves to unknown")
CWD, BASENAME = "/work", "work"

-- Denying `env` degrades the pin silently, the default is fine.
DENY_ENV, NAME = true, "orchestrator"
check(current_name() == "work", "ungranted env falls back to cwd")
DENY_ENV, NAME = false, nil

-- stable_id: the session id when there is one, the cwd label otherwise.
SID = "s-42"
check(stable_id() == "s-42", "session id is the stable address")
SID = nil
check(stable_id() == "cwd-work", "headless load falls back to the cwd label")

-- Target names must stay one path component.
check(valid_peer_name("agent-gateway"), "bare name is valid")
check(not valid_peer_name(""), "empty name invalid")
check(not valid_peer_name(".."), "traversal invalid")
check(not valid_peer_name("a/b"), "separator invalid")
check(not valid_peer_name(nil), "nil invalid")

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all naming cases resolved as documented")
