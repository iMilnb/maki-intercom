-- Standalone test for socket directory resolution in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/socket_dir.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("local function socket_dir()", 1, true), "socket_dir marker missing")
local stop = assert(src:find("\nlocal SOCKET_DIR,", start, true), "socket_dir binding marker missing")
local code = src:sub(start, stop - 1)

-- socket_dir() is extracted on its own, so the constants it reads from its
-- enclosing file arrive as globals here. Same for the stubs: the loaded chunk
-- looks up `maki` globally, which is how the plugin reaches it at runtime.
SOCKET_DIR_NAME = "intercom"
SOCKET_DIR_ENV = "MAKI_PEONS_DIR"
SOCKET_DIR_ENV_LEGACY = "MAKI_INTERCOM_DIR"
FALLBACK_SOCKET_DIR = "/tmp/maki-intercom"

-- env_get is above the socket_dir slice; load the plugin's real one.
local eg_start = assert(src:find("local warned_legacy", 1, true), "env_get marker missing")
local eg_stop = assert(src:find("\nlocal function short_id", 1, true), "short_id marker missing")
env_get = assert(load(src:sub(eg_start, eg_stop - 1) .. "\nreturn env_get", "env_get"))()

local ENV, DENY_ENV, HOME, LEGACY_ONLY
local WARNS = {}
local socket_dir = assert(load(code .. "\nreturn socket_dir", "socket_dir"))()

maki = {
  uv = {
    os_getenv = function(name)
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      if LEGACY_ONLY then
        if name == SOCKET_DIR_ENV_LEGACY then return ENV end
        return nil
      end
      if name == SOCKET_DIR_ENV then return ENV end
      return nil
    end,
    os_homedir = function() return HOME end,
  },
  log = { warn = function(msg) WARNS[#WARNS + 1] = msg end },
  fs = {
    abspath = function(p)
      if p:sub(1, 1) == "~" then p = "/home/dev" .. p:sub(2) end
      if p:sub(1, 1) ~= "/" then p = "/work/cwd/" .. p end
      return p
    end,
    joinpath = function(...) return table.concat({ ... }, "/") end,
  },
}

local STATE = "/home/dev/.local/state/maki/intercom"

local cases = {
  { desc = "override wins",                 env = "/run/intercom",  home = "/home/dev", want = "/run/intercom",    src = "$MAKI_PEONS_DIR" },
  { desc = "legacy name honored",           env = "/run/intercom",  home = "/home/dev", want = "/run/intercom",    src = "$MAKI_PEONS_DIR", legacy = true },
  { desc = "override expands ~",            env = "~/shared/inter", home = "/home/dev", want = "/home/dev/shared/inter", src = "$MAKI_PEONS_DIR" },
  { desc = "relative override uses cwd",    env = "shared",         home = "/home/dev", want = "/work/cwd/shared", src = "$MAKI_PEONS_DIR" },
  { desc = "empty override is ignored",     env = "",               home = "/home/dev", want = STATE,              src = "state dir" },
  { desc = "unset override uses state dir", env = nil,              home = "/home/dev", want = STATE,              src = "state dir" },
  { desc = "state dir without a home",      env = nil,              home = nil,         want = FALLBACK_SOCKET_DIR, src = "fallback" },
  { desc = "override beats the fallback",   env = "/run/intercom",  home = nil,         want = "/run/intercom",    src = "$MAKI_PEONS_DIR" },
  { desc = "ungranted env degrades",        env = "/run/intercom",  home = "/home/dev", want = STATE,              src = "state dir", deny = true },
}

local failed = 0
for _, c in ipairs(cases) do
  ENV, DENY_ENV, HOME = c.env, c.deny or false, c.home
  LEGACY_ONLY = c.legacy or false
  local ok, dir, source = pcall(socket_dir)
  local pass = ok and dir == c.want and source == c.src
  if not pass then failed = failed + 1 end
  local got = pass and (tostring(dir) .. " [" .. tostring(source) .. "]") or tostring(dir)
  print((pass and "OK   " or "FAIL ") .. c.desc .. " -> " .. got)
  if not pass then
    print("     expected " .. tostring(c.want) .. " [" .. tostring(c.src) .. "]")
  end
end

if failed > 0 then
  print(failed .. " of " .. #cases .. " cases failed")
  os.exit(1)
end
print("all " .. #cases .. " socket directory cases resolved as documented")
