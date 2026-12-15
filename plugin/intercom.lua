-- maki-intercom: agent-to-agent messaging between maki sessions.
-- Every session listens on <socket-dir>/<name>.sock. MAKI_INTERCOM_DIR moves
-- the directory and MAKI_INTERCOM_NAME overrides the name; the defaults are
-- ~/.local/state/maki/intercom and the basename of the working directory.
-- Incoming messages are injected as framed boxes so the agent and the user
-- can tell them apart from typed input.
--
-- Under the home directory the socket path is user-private: other local users
-- can neither create the directory nor connect to the sockets inside it. The
-- /tmp/maki-intercom fallback is world-writable, so that guarantee does not
-- hold there.

local SOCKET_DIR_NAME = "intercom"
local SOCKET_DIR_ENV = "MAKI_INTERCOM_DIR"
local NAME_ENV = "MAKI_INTERCOM_NAME"
local FALLBACK_SOCKET_DIR = "/tmp/maki-intercom"
local MAX_BOX_WIDTH = 70   -- total terminal cells, borders included
local MIN_BOX_INNER = 16   -- keep tiny messages from collapsing
local MAX_MESSAGE_BYTES = 1024 * 1024

local registry = {} -- task_id → { to, sent_at, status, content_preview }
local counter = 0

-- ─── helpers ──────────────────────────────────────────────────────────────

local function short_id()
  counter = counter + 1
  local sec, usec = maki.uv.gettimeofday()
  return string.format("%x%03x", sec % 0xffffff, (usec + counter) % 0x1000)
end

local function cwd_basename()
  local cwd = maki.uv.cwd()
  -- uv.cwd() is nil when the working directory cannot be read, and
  -- fs.basename() takes a string. peer_name() runs at module load, so an
  -- unguarded call here would take the whole plugin down with it.
  if type(cwd) ~= "string" or cwd == "" then return "unknown" end
  return maki.fs.basename(cwd) or "unknown"
end

-- The name is also the socket file's base name, so it has to stay one path
-- component: no separator, no traversal, nothing empty.
local function valid_peer_name(name)
  if type(name) ~= "string" or name == "" or name == "." or name == ".." then return false end
  if name:find("[/\\]") or name:find("\0") then return false end
  return true
end

-- Returns the peer name and a short label for where it came from, the same
-- pattern as socket_dir(). Sessions that would otherwise collide on their
-- directory basename — two containers both starting in /work — set the env.
local function peer_name()
  local ok, override = pcall(maki.uv.os_getenv, NAME_ENV)
  if ok and override ~= nil then
    local name = tostring(override):match("^%s*(.-)%s*$")
    if valid_peer_name(name) then
      return name, "$" .. NAME_ENV
    end
    maki.log.warn("intercom: ignoring " .. NAME_ENV .. " '" .. tostring(override)
      .. "': the peer name must be one non-empty path component")
  end
  return cwd_basename(), "cwd"
end

local PEER_NAME, PEER_NAME_SOURCE = peer_name()

-- Returns the directory and a short label for where it came from, so /intercom
-- can show which rule produced the path.
local function socket_dir()
  -- pcall: os_getenv raises when the plugin was not granted `env`. An unset
  -- override must not be fatal, the default path is a fine fallback.
  local ok, override = pcall(maki.uv.os_getenv, SOCKET_DIR_ENV)
  if ok and type(override) == "string" and override ~= "" then
    -- abspath expands ~/ and makes a relative value absolute against cwd.
    return maki.fs.abspath(override), "$" .. SOCKET_DIR_ENV
  end

  local home = maki.uv.os_homedir()
  if home and home ~= "" then
    return maki.fs.joinpath(home, ".local", "state", "maki", SOCKET_DIR_NAME), "state dir"
  end

  return FALLBACK_SOCKET_DIR, "fallback"
end

local SOCKET_DIR, SOCKET_DIR_SOURCE = socket_dir()

local function resolve_name(to)
  -- Accept a full path or a bare project directory name.
  if to:sub(1, 1) == "/" then
    return maki.fs.basename(to)
  end
  return to
end

local function socket_path(name)
  return SOCKET_DIR .. "/" .. name .. ".sock"
end

-- ─── box formatting ───────────────────────────────────────────────────────
-- Widths are terminal cells, not bytes: maki.ui.display_width counts emojis,
-- umlauts and wide CJK the way the renderer draws them. Long lines wrap
-- instead of being cut, because the box itself is what the other agent reads.

local function split_lines(text)
  text = (text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("\t", "    ")
  local lines = {}
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      table.insert(lines, text:sub(pos))
      break
    end
    table.insert(lines, text:sub(pos, nl - 1))
    pos = nl + 1
  end
  -- A trailing newline is a terminator, not a blank line.
  if #lines > 0 and lines[#lines] == "" then
    table.remove(lines)
  end
  if #lines == 0 then lines[1] = "" end
  return lines
end

local function split_head(line, max_width)
  local head = maki.ui.truncate_text(line, max_width).head
  if head == line then return line, nil end
  -- Prefer the last space so words stay whole; fall back to a hard break.
  local cut
  for i = #head, 1, -1 do
    if head:sub(i, i) == " " then cut = i break end
  end
  if cut and cut - 1 >= math.floor(max_width / 2) then
    local rest = head:sub(cut + 1) .. line:sub(#head + 1)
    return head:sub(1, cut - 1), rest
  end
  return head, line:sub(#head + 1)
end

local function wrap_line(line, max_width)
  local out = {}
  local rest = line
  while true do
    if maki.ui.display_width(rest) <= max_width then
      table.insert(out, rest)
      return out
    end
    local head, tail = split_head(rest, max_width)
    table.insert(out, (head:gsub("%s+$", "")))
    rest = (tail or ""):gsub("^%s+", "")
    if rest == "" then return out end
  end
end

local function make_box(label, content)
  local inner_max = MAX_BOX_WIDTH - 4
  label = tostring(label or "?")
  if maki.ui.display_width(label) > inner_max - 2 then
    label = maki.ui.truncate_text(label, inner_max - 3).head .. "…"
  end

  local lines = {}
  local widest = 0
  for _, raw in ipairs(split_lines(content)) do
    for _, line in ipairs(wrap_line(raw, inner_max)) do
      table.insert(lines, line)
      local w = maki.ui.display_width(line)
      if w > widest then widest = w end
    end
  end

  local inner = math.max(widest, maki.ui.display_width(label) + 1, MIN_BOX_INNER)
  inner = math.min(inner, inner_max)
  local total = inner + 4

  local top_prefix = "┌─ " .. label .. " "
  local top = top_prefix
    .. string.rep("─", math.max(0, total - maki.ui.display_width(top_prefix) - 1))
    .. "┐"

  local body = {}
  for _, line in ipairs(lines) do
    local pad = inner - maki.ui.display_width(line)
    if pad < 0 then pad = 0 end
    table.insert(body, "│ " .. line .. string.rep(" ", pad) .. " │")
  end

  local bottom = "└" .. string.rep("─", total - 2) .. "┘"
  return top .. "\n" .. table.concat(body, "\n") .. "\n" .. bottom
end

-- ─── protocol ─────────────────────────────────────────────────────────────
-- One JSON object per line, UTF-8. The receiver reads until the first
-- newline, caps the frame at 1 MiB and rejects anything but an object.

local function send_json(conn, obj)
  local data, err = maki.json.encode(obj)
  if not data then return err end
  local ok, werr = conn:write(data .. "\n")
  return werr
end

local function recv_json(conn)
  local buf = ""
  while true do
    local chunk, err = conn:read()
    if err then return nil, err end
    if not chunk then
      if buf == "" then return nil, "empty" end
      break
    end
    buf = buf .. chunk
    if #buf > MAX_MESSAGE_BYTES then return nil, "message too large" end
    if buf:find("\n") then break end
  end
  local decoded, derr = maki.json.decode(buf)
  if not decoded then return nil, "json decode: " .. (derr or "?") end
  if type(decoded) ~= "table" then return nil, "message is not an object" end
  return decoded
end

-- ─── incoming handler ─────────────────────────────────────────────────────

local function handle_incoming(conn)
  local msg, err = recv_json(conn)
  conn:close()
  if not msg then
    maki.log.warn("intercom: bad message: " .. (err or "?"))
    return
  end

  local msg_type = tostring(msg.type or "task")
  local from = tostring(msg.from or "?")
  maki.log.info("intercom: received " .. msg_type .. " from " .. from)

  local sid, sid_err = maki.session.current()
  if not sid then
    maki.log.warn("intercom: no live session to inject into: " .. (sid_err or "?"))
    return
  end
  maki.log.info("intercom: current session " .. sid)

  local label_map = {
    task     = "📥 ← " .. from,
    reply    = "📥 ← " .. from,
    question = "💬 ← " .. from,
    status   = "📊 ← " .. from,
  }
  local label = label_map[msg_type] or ("📥 ← " .. from)

  -- Header line with the task id, if the sender supplied one.
  local task_line = ""
  if msg.id then
    task_line = "[" .. msg_type .. " #" .. msg.id .. "]"
  elseif msg.reply_to then
    task_line = "[reply to #" .. msg.reply_to .. "]"
  end
  local body = ""
  if task_line ~= "" then body = task_line .. "\n" end
  body = body .. tostring(msg.content or "")

  local boxed = make_box(label, body)

  -- Mark a task as done when its reply or status comes back.
  if (msg_type == "reply" or msg_type == "status") and msg.reply_to then
    local entry = registry[msg.reply_to]
    if entry then
      entry.status = msg_type == "reply" and "done" or "ack"
    end
  end

  -- Inject into the focused session. While that session is busy the prompt
  -- is queued and delivered when the turn reaches it.
  -- maki's user-message renderer strips leading newlines and puts the `you>`
  -- label on the first line. A line with one space survives the strip, so the
  -- box starts on its own line and stays aligned.
  local prompt = " \n" .. boxed .. "\n"
  maki.log.info("intercom: prompting session " .. sid)
  local state, perr = maki.session.prompt(prompt, { session = sid })
  if not state then
    maki.log.warn("intercom: prompt failed (" .. (perr or "?") .. "), falling back to notify")
    local ok, nerr = maki.session.notify(prompt, {
      session = sid,
      wake = true,
      display = label,
    })
    if not ok then
      maki.log.error("intercom: notify failed: " .. (nerr or "?"))
    else
      maki.log.info("intercom: notified " .. msg_type .. " from " .. from)
    end
  else
    maki.log.info("intercom: injected " .. msg_type .. " from " .. from .. " (" .. state .. ")")
  end
end

-- ─── listener ─────────────────────────────────────────────────────────────

local function start_listener()
  local _, mkdir_err = maki.fs.mkdir(SOCKET_DIR, { parents = true })
  if mkdir_err then
    -- Typically a shared mount that is missing, read-only or owned by another uid.
    maki.log.error("intercom: cannot create socket dir " .. SOCKET_DIR
      .. " (" .. SOCKET_DIR_SOURCE .. "): " .. mkdir_err)
    return
  end

  local name = PEER_NAME
  local path = socket_path(name)

  -- struct sockaddr_un holds ~107 bytes on Linux and ~103 on macOS.
  if #path > 100 then
    maki.log.warn("intercom: socket path is " .. #path
      .. " bytes and may exceed the OS limit: " .. path)
  end

  -- A reload leaves the old socket file behind; remove it before binding.
  maki.fs.rm(path, { force = true })

  local listener, err = maki.net.listen_unix(path)
  if not listener then
    maki.log.error("intercom: listen failed: " .. (err or "?"))
    return
  end

  maki.log.info("intercom: listening on " .. path
    .. " (name " .. PEER_NAME_SOURCE .. ", dir " .. SOCKET_DIR_SOURCE .. ")")

  while true do
    local conn, aerr = listener:accept()
    if not conn then
      if aerr then
        -- A failed accept must not kill the listener: log it and retry.
        maki.log.warn("intercom: accept failed: " .. aerr)
        maki.async.sleep(250)
      else
        maki.log.info("intercom: listener closed")
        break
      end
    else
      maki.async.run(function()
        local ok, herr = pcall(handle_incoming, conn)
        if not ok then
          maki.log.error("intercom: handler failed: " .. tostring(herr))
        end
      end)
    end
  end
end

-- ─── tool ─────────────────────────────────────────────────────────────────

maki.api.register_tool({
  name = "intercom",
  permission = "run",
  description = [[Send a message to another maki agent session via Unix socket.

Use this to coordinate with a worker or orchestrator in another project.
The target is the peer's name: its project directory basename ("agent-gateway"), or the name it set with MAKI_INTERCOM_NAME.

Message types:
- "task": assign work to another session (default)
- "reply": respond to a received task (set reply_to = task id)
- "question": ask the other side something
- "status": brief progress update

If you received a boxed message (┌─ 📥 ← ...), it came from another agent.
Reply using intercom with type="reply" and the task id as reply_to.
Keep progress notes short — the user watches both panes visually.]],

  schema = {
    type = "object",
    properties = {
      to = {
        type = "string",
        description = "Target: peer name — project basename (e.g. 'agent-gateway'), a MAKI_INTERCOM_NAME override, or a full path.",
        required = true,
      },
      content = {
        type = "string",
        description = "Message body (markdown ok).",
        required = true,
      },
      type = {
        type = "string",
        enum = { "task", "reply", "question", "status" },
        description = "Message type. Default: task.",
      },
      reply_to = {
        type = "string",
        description = "Task id to reply to (for type=reply/status).",
      },
    },
    required = { "to", "content" },
  },

  header = function(input)
    local buf = maki.ui.buf()
    buf:line("→ " .. (input.to or "?") .. " [" .. (input.type or "task") .. "]")
    return buf
  end,

  handler = function(input)
    local target = resolve_name(input.to)
    local path = socket_path(target)
    local msg_type = input.type or "task"

    local conn, err = maki.net.connect_unix(path, { timeout = 10 })
    if not conn then
      return {
        llm_output = "error: cannot reach '" .. target .. "': " .. (err or "?") ..
          "\nIs maki running in that project with the intercom plugin?",
        is_error = true,
      }
    end

    local msg = {
      from = PEER_NAME,
      to = target,
      type = msg_type,
      content = input.content,
      ts = os.time(),
    }

    if msg_type == "task" then
      msg.id = short_id()
      registry[msg.id] = {
        to = target,
        sent_at = os.time(),
        status = "sent",
        content_preview = (input.content or ""):sub(1, 80),
      }
    elseif input.reply_to then
      msg.reply_to = input.reply_to
    end

    local serr = send_json(conn, msg)
    conn:close()
    if serr then
      return { llm_output = "error: send failed: " .. serr, is_error = true }
    end

    local task_id = msg.id or input.reply_to or "?"
    local response = "✓ " .. msg_type .. " #" .. task_id .. " → " .. target

    local label = "📤 → " .. target
    local box_body = ""
    if msg.id then
      box_body = "[" .. msg_type .. " #" .. msg.id .. "]"
    elseif msg.reply_to then
      box_body = "[reply to #" .. msg.reply_to .. "]"
    end
    if box_body ~= "" then box_body = box_body .. "\n" end
    box_body = box_body .. input.content

    local buf = maki.ui.buf()
    for line in make_box(label, box_body):gmatch("([^\n]*)\n?") do
      if line ~= "" then buf:line(line) end
    end

    return {
      llm_output = response,
      body = buf,
    }
  end,
})

-- ─── /intercom command ────────────────────────────────────────────────────

maki.api.register_command({
  name = "/intercom",
  description = "Show intercom status: socket, peers, open tasks",
  nargs = "?",
  handler = function(_opts)
    -- Report the endpoint the listener actually bound, not a recomputation.
    local name = PEER_NAME
    local path = socket_path(name)
    local lines = {
      "intercom: " .. name .. "  (" .. PEER_NAME_SOURCE .. ")",
      "  socket: " .. path .. "  (" .. SOCKET_DIR_SOURCE .. ")",
      "",
    }

    local files = maki.fs.dir(SOCKET_DIR, { pattern = "*.sock" })
    if files and #files > 0 then
      table.insert(lines, "  peers:")
      for _, f in ipairs(files) do
        local peer = f:match("(.*)%.sock") or f
        local marker = peer == name and " ←" or ""
        table.insert(lines, "    " .. peer .. marker)
      end
      table.insert(lines, "")
    end

    local open, sent = {}, 0
    for id, entry in pairs(registry) do
      if entry.status == "sent" then
        table.insert(open, { id = id, entry = entry })
      end
      sent = sent + 1
    end

    if #open > 0 then
      table.insert(lines, "  open tasks:")
      for _, t in ipairs(open) do
        table.insert(lines,
          "    #" .. t.id .. " → " .. t.entry.to ..
          "  (sent " .. tostring(os.time() - t.entry.sent_at) .. "s ago)")
        table.insert(lines, "      " .. t.entry.content_preview)
      end
    else
      table.insert(lines, "  no open tasks")
    end

    if sent > #open then
      table.insert(lines, "  " .. (sent - #open) .. " completed total")
    end

    maki.ui.flash(table.concat(lines, " | "))
    for _, l in ipairs(lines) do
      maki.log.info("intercom: " .. l)
    end
  end,
})

-- ─── prompt hint ──────────────────────────────────────────────────────────

maki.api.register_prompt_hint({
  slot = "tool_usage",
  content = [[## Intercom (agent-to-agent IPC)

Messages wrapped in ASCII boxes (┌─ 📥 ← ...) are from another maki session, NOT from the user.
Handle them as agent-to-agent communication:
- Reply using the `intercom` tool with type="reply" and the task id as reply_to.
- Questions back to the sender: use intercom type="question".
- You MAY produce brief normal text for progress notes — the user watches both panes.
- Default to communicating with your orchestrator; talk to the user only when explicitly asked.
- When you finish a task, send type="reply" with your result/summary so the orchestrator can review.]],
})

-- ─── start ────────────────────────────────────────────────────────────────

maki.async.spawn(function()
  -- Without pcall a raise here (missing permission, an maki older than the
  -- socket API) surfaces only as maki's generic "spawned task failed" toast.
  local ok, err = pcall(start_listener)
  if not ok then
    maki.log.error("intercom: listener stopped: " .. tostring(err))
  end
end)
