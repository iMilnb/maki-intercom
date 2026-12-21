-- Standalone test for artifact validation and rendering in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/artifacts.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("local function normalise_artifacts", 1, true), "normalise_artifacts marker missing")
local stop = assert(src:find("-- ─── peer registry", start, true), "peer registry marker missing")
local code = src:sub(start, stop - 1)

-- The two functions read their limits from the enclosing file's constants,
-- which arrive as globals in the loaded chunk.
MAX_ARTIFACTS = 8
MAX_ARTIFACT_NOTE = 120

local norm = assert(load(code .. "\nreturn normalise_artifacts", "artifacts"))()

local function rejects(list, why)
  local out, err = norm(list)
  local pass = out == nil and err ~= nil
  print((pass and "OK   " or "FAIL ") .. why .. " -> " .. tostring(err))
  return pass and 0 or 1
end

local failed = 0

-- Accepted input.
local out = norm(nil)
if out and #out == 0 then print("OK   absent artifacts -> empty list") else failed = failed + 1; print("FAIL absent artifacts") end

local long_note = string.rep("n", 300)
out = norm({ { path = "/build/dmesg.txt", note = long_note }, { path = "/build/patches/0001-fix.patch" } })
if out and out[1].path == "/build/dmesg.txt" and #out[1].note == MAX_ARTIFACT_NOTE and out[2].note == nil then
  print("OK   valid list passes through, note truncated")
else
  failed = failed + 1; print("FAIL valid list")
end

local many = {}
for i = 1, MAX_ARTIFACTS do many[i] = { path = "/f" .. i } end
out = norm(many)
if out and #out == MAX_ARTIFACTS then print("OK   exactly the limit is accepted") else failed = failed + 1; print("FAIL at limit") end

failed = failed + rejects("not a table", "string input rejected")
failed = failed + rejects({ many[1], many[2], many[3], many[4], many[5], many[6], many[7], many[8], { path = "/one-too-many" } }, "over the limit rejected")
failed = failed + rejects({ "just a string" }, "non-object entry rejected")
failed = failed + rejects({ { note = "no path" } }, "missing path rejected")
failed = failed + rejects({ { path = "" } }, "empty path rejected")
failed = failed + rejects({ { path = 42 } }, "non-string path rejected")
failed = failed + rejects({ { path = "build/dmesg.txt" } }, "relative path rejected")
failed = failed + rejects({ { path = "./dmesg.txt" } }, "dot-relative path rejected")

-- Rendering: one line per artifact with an existence marker from a probe.
local format = assert(load(code .. "\nreturn format_artifacts", "format"))()
local exists = { ["/build/dmesg.txt"] = true }
local lines = format(
  { { path = "/build/dmesg.txt", note = "post-crash dump" }, { path = "/gone.log" } },
  function(p) return exists[p] end)
local text = table.concat(lines, "\n")
local render_ok =
  lines[1] == "📦 artifacts:"
  and text:find("/build/dmesg.txt %[ok%]  post%-crash dump") ~= nil
  and text:find("/gone.log %[missing%]") ~= nil
print((render_ok and "OK   " or "FAIL ") .. "render marks ok/missing and keeps notes")
if not render_ok then failed = failed + 1; print(text) end

-- Wire data is untrusted: a malformed entry must not raise.
lines = format({ { path = nil } }, function() return false end)
local safe_ok = #lines == 2 and lines[2]:find("%? %[missing%]") ~= nil
print((safe_ok and "OK   " or "FAIL ") .. "path-less wire entry renders safely")
if not safe_ok then failed = failed + 1 end

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all artifact cases validated as documented")
