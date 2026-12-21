-- Standalone test for master mode in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua5.4 tests/master.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

-- The pure master helpers only; the gated registration lives behind
-- `if MASTER then` and is deliberately outside the extracted range.
local start = assert(src:find("-- ─── master mode", 1, true), "master mode marker missing")
local stop = assert(src:find("if MASTER then", start, true), "MASTER gate marker missing")
local code = src:sub(start, stop - 1)

MASTER_ENV = "MAKI_MASTER"
MAX_PLAN_LEN = 40
MAX_BRIEF_STEPS = 8
MAX_BRIEF_AVOID = 4
MAX_BROADCAST_PEERS = 16
STALE_AFTER = 300
OPEN_STATES = { submitted = true, working = true, input_required = true, ack = true }

local ENV, DENY_ENV
maki = {
  uv = {
    os_getenv = function(name)
      if DENY_ENV then error("permission denied: 'env' not granted for this plugin") end
      if name == MASTER_ENV then return ENV end
      return nil
    end,
  },
}

local master_mode, normalise_plan, normalise_list, format_brief, plan_summary, broadcast_plan =
  assert(load(code .. [[
return master_mode, normalise_plan, normalise_list, format_brief, plan_summary, broadcast_plan]], "master"))()

local failed = 0
local function check(ok, desc)
  if ok then print("OK   " .. desc) else failed = failed + 1; print("FAIL " .. desc) end
end

-- master_mode: only affirmative values turn the fleet tool on; the
-- extraction ran it once at load with the env unset, which must be false.
local modes = {
  { nil, false }, { "1", true }, { " true ", true }, { "YES", true },
  { "on", true }, { "0", false }, { "no", false }, { "", false },
}
for _, c in ipairs(modes) do
  ENV, DENY_ENV = c[1], false
  check(master_mode() == c[2], "master_mode(" .. tostring(c[1]) .. ") = " .. tostring(c[2]))
end
ENV, DENY_ENV = "1", true
check(master_mode() == false, "ungranted env is not master")
ENV, DENY_ENV = nil, false

-- Plans: trimmed, folded, length-capped; junk is an error, blanks absent.
check(normalise_plan(nil) == nil, "absent plan stays absent")
check(normalise_plan("  bisect-rcu  ") == "bisect-rcu", "plan trimmed")
check(normalise_plan("a\nb") == "a b", "plan folded to one line")
check(normalise_plan("") == nil, "blank plan is absent")
local p, perr = normalise_plan(42)
check(p == nil and perr ~= nil, "non-string plan errors")
check(#normalise_plan(string.rep("p", 90)) == MAX_PLAN_LEN, "plan truncated")

-- Brief step lists: trimmed, blanks dropped, strict about shape and size.
local l = normalise_list({ " run make ", "", "  " }, "steps", MAX_BRIEF_STEPS)
check(#l == 1 and l[1] == "run make", "steps trimmed and blanks dropped")
check(#normalise_list(nil, "steps", MAX_BRIEF_STEPS) == 0, "absent list is empty")
local _, e = normalise_list("x", "steps", MAX_BRIEF_STEPS)
check(e ~= nil, "non-table list errors")
_, e = normalise_list({ 1 }, "steps", MAX_BRIEF_STEPS)
check(e ~= nil, "non-string entry errors")
_, e = normalise_list({ "a", "b", "c", "d", "e", "f", "g", "h", "i" }, "steps", MAX_BRIEF_STEPS)
check(e ~= nil, "steps limited to the cap")

-- Briefs: rigid GOAL/STEPS/DO NOT/REPORT for the weaker receiver.
local brief = format_brief({
  goal = "bisect the boot hang",
  steps = { "git bisect start v6.8 v6.7", "run /work/boot.sh each step" },
  avoid = { "do not push", "do not reboot the host" },
  report = "bad commit sha + one line why",
})
check(brief:find("GOAL: bisect the boot hang", 1, true) == 1, "brief starts with GOAL")
check(brief:find("  1. git bisect start", 1, true), "steps are numbered")
check(brief:find("  2. run /work/boot.sh", 1, true), "steps keep order")
check(brief:find("DO NOT:", 1, true), "avoid section present")
check(brief:find("REPORT: bad commit sha", 1, true), "report defines done")
local minimal = format_brief({ goal = "g", steps = {}, avoid = {}, report = "" })
check(not minimal:find("STEPS:") and not minimal:find("DO NOT:"), "bare brief has no empty sections")
check(minimal:find("REPORT: short summary", 1, true), "report falls back to a default")

-- Plan aggregation over an injected registry and clock.
local reg = {
  t1 = { to = "iq4", sent_at = 1000, state = "completed" },
  t2 = { to = "iq4", sent_at = 1001, state = "working" },
  t3 = { to = "iq3", sent_at = 1002, state = "submitted" },
  t4 = { to = "iq3", sent_at = 1003, state = "input_required" },
  t5 = { to = "iq3", sent_at = 1004, state = "bogus" },
}
local pl = { p = { created_at = 999, task_ids = { "t1", "t2", "t3", "t4", "t5" } } }
local now = 1400
local s = plan_summary(pl, reg, "p", now)
check(s ~= nil and s.total == 4, "plan counts only known states")
check(s.completed == 1 and s.working == 1 and s.submitted == 1 and s.input_required == 1,
  "per-state tallies")
check(#s.open == 3, "open tasks collected")
check(s.stale == 1, "old silent task is stale")
check(s.open[1].id == "t2", "open sorted oldest first")
check(plan_summary(pl, reg, "nope", now) == nil, "unknown plan returns nil")
local es = plan_summary({ e = { created_at = 0, task_ids = {} } }, reg, "e", now)
check(es.total == 0 and #es.open == 0, "empty plan aggregates to zero")

-- broadcast fan-out: live peers only, self excluded, stale and over-cap named.
local bp = {
  { id = "self",  name = "master", fresh = true },
  { id = "id-a",  name = "iq4",    fresh = true },
  { id = "id-b",  name = "iq3",    fresh = true },
  { id = "id-c",  name = "ghost",  fresh = false },
}
local bt, bs, bo = broadcast_plan(bp, "self")
check(#bt == 2 and bt[1].name == "iq4" and bt[2].name == "iq3",
  "broadcast targets fresh peers, excludes self")
check(#bs == 1 and bs[1] == "ghost", "stale peers reported, never targeted")
check(#bo == 0, "no over-cap under the fuse")
local many = {}
for i = 1, MAX_BROADCAST_PEERS + 4 do
  many[i] = { id = "p" .. i, name = "p" .. i, fresh = true }
end
local mt, _, mo = broadcast_plan(many, "self")
check(#mt == MAX_BROADCAST_PEERS and #mo == 4, "fan-out capped, overflow reported")
check(select("#", broadcast_plan({}, "self")) == 3, "empty fleet fans out to nothing")

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all master mode cases pass")
