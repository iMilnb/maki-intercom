-- Standalone test for the box renderer in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/box.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("%-%- ─── box formatting"), "box section marker missing")
local stop = assert(src:find("%-%- ─── protocol"), "protocol marker missing")
local code = src:sub(start, stop - 1)

-- Minimal stand-in for maki.ui.display_width / truncate_text. Wide emoji and
-- CJK count as two cells, everything else as one.
local function cp_width(cp)
  if cp < 32 then return 0 end
  if cp >= 0x1F300 and cp <= 0x1FAFF then return 2 end
  if cp >= 0x1100 and (cp <= 0x115F
      or (cp >= 0x2E80 and cp <= 0xA4CF)
      or (cp >= 0xAC00 and cp <= 0xD7A3)) then return 2 end
  return 1
end

local function display_width(s)
  local w, i = 0, 1
  while i <= #s do
    w = w + cp_width(utf8.codepoint(s, i))
    i = utf8.offset(s, 2, i) or (#s + 1)
  end
  return w
end

local function truncate_text(s, max_width)
  local w, i = 0, 1
  while i <= #s do
    local cw = cp_width(utf8.codepoint(s, i))
    if w + cw > max_width then break end
    w = w + cw
    i = utf8.offset(s, 2, i) or (#s + 1)
  end
  return { head = s:sub(1, i - 1), tail = s:sub(i) }
end

local env = {
  maki = { ui = { display_width = display_width, truncate_text = truncate_text } },
  string = string, math = math, table = table,
  ipairs = ipairs, tostring = tostring,
  MAX_BOX_WIDTH = 70, MIN_BOX_INNER = 16,
}
local make_box = assert(load(code .. "\nreturn make_box", "box", "t", env))()

local failures = 0

local function check(name, label, content)
  local box = make_box(label, content)
  local lines = {}
  for line in (box .. "\n"):gmatch("([^\n]*)\n") do
    table.insert(lines, line)
  end

  local want = display_width(lines[1])
  local ok = true
  for n, line in ipairs(lines) do
    if display_width(line) ~= want then
      ok = false
      print(("  line %d: width %d, expected %d: %q")
        :format(n, display_width(line), want, line))
    end
  end

  if not ok then failures = failures + 1 end
  print(("== %s: %s (%d cells)"):format(name, ok and "OK" or "RAGGED", want))
  print(box)
  print()
  return box
end

check("short", "📥 ← companion", "Hallo")
check("long line wraps", "📥 ← agent-gateway",
  "This is a long sentence that clearly runs past the sixty-six cell limit and "
  .. "therefore has to wrap onto more than one line without losing any content.")
check("blank lines", "💬 ← x", "first line\n\nsecond line")
check("unbreakable url", "📊 ← x",
  "https://example.com/" .. string.rep("a", 90))
check("empty body", "x", "")
check("umlauts and emoji", "📥 ← yazan", "Grüße aus Zellij 🏓 — äöüß")
check("cjk", "📥 ← 東京", "こんにちは世界、これは折り返しのテストです。")

if failures > 0 then
  error(("%d box test(s) failed"):format(failures))
end
print("all box tests passed")
