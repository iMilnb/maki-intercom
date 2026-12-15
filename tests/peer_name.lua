-- Standalone test for peer name resolution in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/peer_name.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

-- The constants, cwd_basename, valid_peer_name and peer_name sit next to each
-- other at the top of the file; everything after them is unrelated.
local start = assert(src:find("local SOCKET_DIR_NAME", 1, true), "constants marker missing")
local stop = assert(src:find("-- Returns the directory", start, true), "peer_name end marker missing")
local code = src:sub(start, stop - 1)

-- peer_name() is extracted on its own, so the constants and the stubs arrive as
-- globals: the loaded chunk looks up `maki` and `maki.log` globally, which is
-- how the plugin reaches them at runtime.
local ENV, DENY_ENV, CWD, BASENAME
local warns = 0

maki = {
  uv = {
    os_getenv = function()
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      return ENV
    end,
    cwd = function() return CWD end,
  },
  fs = {
    -- Enforce the real signature: fs.basename() takes a string, and passing it
    -- a nil cwd used to raise during module load.
    basename = function(path)
      if type(path) ~= "string" then
        error("fs.basename: expected a string, got " .. type(path))
      end
      return BASENAME
    end,
  },
  log = {
    warn = function(msg)
      warns = warns + 1
      WARNED = WARNED or {}
      table.insert(WARNED, msg)
    end,
  },
}

CWD, BASENAME = "/work", "work"
local peer_name = assert(load(code .. "\nreturn peer_name", "peer_name"))()

local cases = {
  { desc = "override wins",                    env = "orchestrator", cwd = "/work", basename = "work", want = "orchestrator", source = "$MAKI_INTERCOM_NAME", warn = 0 },
  { desc = "override is trimmed",              env = "  worker-2  ", cwd = "/work", basename = "work", want = "worker-2",      source = "$MAKI_INTERCOM_NAME", warn = 0 },
  { desc = "spaces are allowed",               env = "my peer",      cwd = "/work", basename = "work", want = "my peer",       source = "$MAKI_INTERCOM_NAME", warn = 0 },
  { desc = "unset uses cwd basename",          env = nil,            cwd = "/home/dev/api", basename = "api", want = "api",    source = "cwd", warn = 0 },
  { desc = "empty override falls back",        env = "",             cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 1 },
  { desc = "blank override falls back",        env = "   ",          cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 1 },
  { desc = "separator falls back",             env = "a/b",          cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 1 },
  { desc = "traversal falls back",             env = "..",           cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 1 },
  { desc = "dot falls back",                   env = ".",            cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 1 },
  { desc = "ungranted env falls back",         env = "orchestrator", cwd = "/work", basename = "work", want = "work",          source = "cwd", warn = 0, deny = true },
  { desc = "nil cwd is unknown",               env = nil,            cwd = nil, basename = nil, want = "unknown",              source = "cwd", warn = 0 },
  { desc = "empty cwd is unknown",             env = nil,            cwd = "",     basename = nil, want = "unknown",              source = "cwd", warn = 0 },
  { desc = "override survives nil cwd",        env = "orchestrator", cwd = nil,     basename = nil, want = "orchestrator",      source = "$MAKI_INTERCOM_NAME", warn = 0 },
}

local failed = 0
for _, c in ipairs(cases) do
  ENV, DENY_ENV, CWD, BASENAME, warns = c.env, c.deny or false, c.cwd, c.basename, 0
  WARNED = {}
  local ok, name, source = pcall(peer_name)
  local pass = ok and name == c.want and source == c.source and warns == c.warn
  if not pass then failed = failed + 1 end
  local got = pass and (tostring(name) .. " [" .. tostring(source) .. "]") or tostring(name)
  print((pass and "OK   " or "FAIL ") .. c.desc .. " -> " .. got)
  if not pass then
    print("     expected " .. tostring(c.want) .. " [" .. tostring(c.source) .. "], "
      .. c.warn .. " warning(s), got " .. warns)
    for _, w in ipairs(WARNED or {}) do print("     warn: " .. w) end
  end
end

if failed > 0 then
  print(failed .. " of " .. #cases .. " cases failed")
  os.exit(1)
end
print("all " .. #cases .. " peer name cases resolved as documented")
