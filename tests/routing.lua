-- Standalone end-to-end test for target routing through the intercom tool
-- in plugin/intercom.lua: name/id resolution, legacy fallback, ambiguity,
-- and the wire fields a resolved send carries.
-- Needs only Lua 5.4+ (no maki): run `lua5.4 tests/routing.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local function section(a, b)
  local s = assert(src:find(a, 1, true), "section start missing: " .. a)
  local e = assert(src:find(b, s, true), "section end missing: " .. b)
  return src:sub(s, e - 1)
end

-- One chunk: everything from the constants through the peer registry, plus
-- the tool section, so the locals see each other like in the plugin.
local code = table.concat({
  section("local SOCKET_DIR_NAME", "-- ─── incoming handler"),
  section("-- ─── tool", "-- ─── /intercom command"),
}, "\n")

local SOCKDIR = "/home/t/.local/state/maki/intercom"
local FILES = {}            -- path -> content (announcements)
local PATHS = {}            -- socket paths the handler connected to
local SENT = {}             -- raw payloads written, per connect
local CONN_FAIL = {}        -- path -> error string to refuse the connect
local WRITE_PATH            -- last atomic_write (own announcement)
local NOW = os.time()

local function encode(t)
  local parts = {}
  for k, v in pairs(t) do
    parts[#parts + 1] = k .. "=" .. type(v) .. ":" .. tostring(v)
  end
  return table.concat(parts, "\n")
end
local function decode(s)
  if type(s) == "table" then return s end
  local t = {}
  for line in tostring(s):gmatch("[^\n]+") do
    local k, ty, v = line:match("^([^=]+)=([%a]+):(.*)$")
    if k then
      if ty == "number" then v = tonumber(v)
      elseif ty == "boolean" then v = (v == "true") end
      t[k] = v
    end
  end
  return t
end

local SNAP = { title = "New session", model = "m", cwd = "/work/proj" }
TOOLS = {} -- global: the register_tool closure below resolves it at call time
maki = {
  uv = {
    os_getenv = function() return nil end,
    os_homedir = function() return "/home/t" end,
    cwd = function() return "/work/proj" end,
    gettimeofday = function() return 1700000000, 42 end,
  },
  fs = {
    abspath = function(p) return p end,
    joinpath = function(...) return table.concat({ ... }, "/") end,
    basename = function(p) return p:match("([^/]+)$") end,
    dir = function(dir)
      local out = {}
      for path in pairs(FILES) do
        if path:sub(1, #dir + 1) == dir .. "/" and not path:sub(#dir + 2):find("/") then
          out[#out + 1] = path:sub(#dir + 2)
        end
      end
      return out
    end,
    read = function(path) return FILES[path] end,
    atomic_write = function(path, content) WRITE_PATH = path; FILES[path] = content; return true end,
    mkdir = function() return true end,
    rm = function() return nil end,
    metadata = function() return nil end,
  },
  net = {
    connect_unix = function(path)
      PATHS[#PATHS + 1] = path
      if CONN_FAIL[path] then return nil, CONN_FAIL[path] end
      local idx = #PATHS
      return {
        write = function(_, data) SENT[idx] = data; return nil end,
        close = function() end,
      }
    end,
  },
  session = {
    read = function() return SNAP end,
    current = function() return "own-1" end,
  },
  json = { encode = encode, decode = decode },
  ui = {
    buf = function()
      return { lines = {}, line = function(self, l) self.lines[#self.lines + 1] = l end }
    end,
    display_width = function(s) return #s end,
  },
  log = { info = function() end, warn = function() end, error = function() end },
  api = {
    register_tool = function(def) TOOLS[def.name] = def end,
  },
}
assert(load(code, "routing"), "routing chunk failed to compile")()
local intercom = assert(TOOLS.intercom, "intercom tool not registered")

local failed = 0
local function check(ok, desc)
  if ok then print("OK   " .. desc) else failed = failed + 1; print("FAIL " .. desc) end
end
local function reset() PATHS, SENT = {}, {} end

-- A live puppet announced under a title, on its id socket.
FILES[SOCKDIR .. "/peers/id-a.json"] = encode({
  id = "id-a", name = "maki-worker", ts = NOW, model = "UD-IQ4",
  cwd = "/work/linux", socket = SOCKDIR .. "/s-id-a.sock",
})

-- Send by current name: connects to the announced socket, wire carries ids.
reset()
local r = intercom.handler({ to = "maki-worker", content = "run the kselftest batch" })
local sent = decode(SENT[1])
check(r.llm_output:find("maki%-worker %(id%-a%)") ~= nil, "response names peer and id")
check(PATHS[1] == SOCKDIR .. "/s-id-a.sock", "name resolves to the announced socket")
check(sent.from == "proj" and sent.from_id == "own-1"
  and sent.to == "maki-worker" and sent.to_id == "id-a"
  and sent.type == "task" and sent.v == 2 and type(sent.id) == "string",
  "wire carries from/from_id/to/to_id")

-- Reply by the id shown in a received box header.
reset()
r = intercom.handler({ to = "id-a", type = "reply", reply_to = "t77", content = "done" })
check(PATHS[1] == SOCKDIR .. "/s-id-a.sock" and decode(SENT[1]).reply_to == "t77",
  "session id addresses directly")

-- Ambiguity: error lists candidates, nothing is sent.
FILES[SOCKDIR .. "/peers/id-b.json"] = encode({
  id = "id-b", name = "maki-worker", ts = NOW, socket = SOCKDIR .. "/s-id-b.sock",
})
reset()
r = intercom.handler({ to = "maki-worker", content = "x" })
check(r.is_error and r.llm_output:find("matches 2", 1, true)
  and r.llm_output:find("id-a", 1, true) and r.llm_output:find("id-b", 1, true),
  "ambiguous name refuses and lists candidate ids")
check(#PATHS == 0, "ambiguous name connects nowhere")
FILES[SOCKDIR .. "/peers/id-b.json"] = nil

-- Unknown name: legacy socket probe attempted, honest error with live list.
reset()
CONN_FAIL[SOCKDIR .. "/ghost.sock"] = "connection refused"
r = intercom.handler({ to = "ghost", content = "x" })
check(PATHS[1] == SOCKDIR .. "/ghost.sock", "unknown name probes the legacy socket")
check(r.is_error and r.llm_output:find("no live session named 'ghost'", 1, true)
  and r.llm_output:find("maki-worker", 1, true),
  "dead legacy name answers with the live session list")
CONN_FAIL[SOCKDIR .. "/ghost.sock"] = nil

-- Id-shaped unknown: direct connect to s-<id>.sock, honest connect error.
reset()
local longid = "session-018f2b3c4d5e6f7089ab"
CONN_FAIL[SOCKDIR .. "/s-" .. longid .. ".sock"] = "no such file"
r = intercom.handler({ to = longid, content = "x" })
check(PATHS[1] == SOCKDIR .. "/s-" .. longid .. ".sock", "id-shaped target probes its id socket")
check(r.is_error and r.llm_output:find("cannot reach", 1, true), "dead id fails honestly")
CONN_FAIL[SOCKDIR .. "/s-" .. longid .. ".sock"] = nil

-- A rename between heartbeats: the send refreshes the name and announces.
SNAP = { title = "maki-chief", model = "m", cwd = "/work/proj" }
reset(); WRITE_PATH = nil
r = intercom.handler({ to = "id-a", content = "follow-up" })
check(decode(SENT[1]).from == "maki-chief", "renamed title goes out as `from` immediately")
check(WRITE_PATH == SOCKDIR .. "/peers/own-1.json", "rename re-announces before sending")

-- Validation survives resolution: traversal never reaches the socket layer.
reset()
r = intercom.handler({ to = "../outside", content = "x" })
check(r.is_error and #PATHS == 0, "traversal target refused without connecting")

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all routing cases pass")
