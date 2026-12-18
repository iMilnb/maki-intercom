-- Standalone test for task state transitions in plugin/intercom.lua.
-- Needs only Lua 5.4+ (no maki): run `lua tests/lifecycle.lua` from the repo root.

local src_path = "plugin/intercom.lua"
local src = assert(io.open(src_path, "r")):read("a")

local start = assert(src:find("local OPEN_STATES", 1, true), "OPEN_STATES marker missing")
local stop = assert(src:find("-- ─── artifacts", start, true), "artifacts marker missing")
local code = src:sub(start, stop - 1)

local normalise, next_state =
  assert(load(code .. "\nreturn normalise_state, next_task_state", "lifecycle"))()

local cases = {
  -- Legacy wire: no state field behaves exactly as before the states landed.
  { desc = "legacy status -> ack",
    entry = { state = "submitted" }, t = "status", msg = { reply_to = "t1" }, want = "ack" },
  { desc = "legacy reply -> completed",
    entry = { state = "submitted" }, t = "reply", msg = { reply_to = "t1" }, want = "completed" },

  -- Explicit states.
  { desc = "status state=working",
    entry = { state = "submitted" }, t = "status", msg = { reply_to = "t1", state = "working" }, want = "working" },
  { desc = "status state=failed is terminal",
    entry = { state = "working" }, t = "status", msg = { reply_to = "t1", state = "failed" }, want = "failed" },
  { desc = "reply state=cancelled overrides default",
    entry = { state = "working" }, t = "reply", msg = { reply_to = "t1", state = "cancelled" }, want = "cancelled" },
  { desc = "case-insensitive state",
    entry = { state = "working" }, t = "status", msg = { reply_to = "t1", state = "Working" }, want = "working" },
  { desc = "unknown state falls back to default",
    entry = { state = "working" }, t = "status", msg = { reply_to = "t1", state = "bogus" }, want = "ack" },

  -- A question referencing a task means the peer is waiting on input.
  { desc = "question -> input_required",
    entry = { state = "working" }, t = "question", msg = { reply_to = "t1" }, want = "input_required" },
  { desc = "input_required can move back to working",
    entry = { state = "input_required" }, t = "status", msg = { reply_to = "t1", state = "working" }, want = "working" },

  -- No transition: no reference, unknown type, terminal entry.
  { desc = "no reply_to references nothing",
    entry = { state = "working" }, t = "status", msg = {}, want = nil },
  { desc = "unknown message type leaves state alone",
    entry = { state = "working" }, t = "banana", msg = { reply_to = "t1" }, want = nil },
  { desc = "terminal completed is never reopened",
    entry = { state = "completed" }, t = "reply", msg = { reply_to = "t1" }, want = nil },
  { desc = "terminal failed is never reopened",
    entry = { state = "failed" }, t = "status", msg = { reply_to = "t1", state = "working" }, want = nil },
  { desc = "unknown entry state leaves state alone",
    entry = { state = "banana" }, t = "status", msg = { reply_to = "t1" }, want = nil },
  { desc = "missing entry is nil-safe",
    entry = nil, t = "status", msg = { reply_to = "t1" }, want = nil },
}

local failed = 0
for _, c in ipairs(cases) do
  local got = next_state(c.entry, c.t, c.msg)
  local pass = got == c.want
  if not pass then failed = failed + 1 end
  print((pass and "OK   " or "FAIL ") .. c.desc .. " -> " .. tostring(got))
  if not pass then print("     expected " .. tostring(c.want)) end
end

-- normalise_state directly: only the vocabulary is accepted.
local state_cases = {
  { v = "submitted", want = "submitted" },
  { v = "WORKING", want = "working" },
  { v = "sent", want = nil },        -- the old wire value is not a state
  { v = "banana", want = nil },
  { v = 7, want = nil },
  { v = nil, want = nil },
}
for _, c in ipairs(state_cases) do
  local got = normalise(c.v)
  local pass = got == c.want
  if not pass then failed = failed + 1 end
  print((pass and "OK   " or "FAIL ") .. "normalise_state " .. tostring(c.v) .. " -> " .. tostring(got))
end

if failed > 0 then
  print(failed .. " cases failed")
  os.exit(1)
end
print("all lifecycle cases tracked as documented")
