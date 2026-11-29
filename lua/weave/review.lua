local Workspace = require("weave.review.workspace")
local Observe = require("weave.review.observe")
local Config = require("weave.config")
local M = {}
local sessions, standalone = {}, {}
local journals = setmetatable({}, { __mode = "v" })
local start_observer
local function diff(before, after, opts) return vim.text.diff(before or "", after or "", opts) end

local function same(a, b)
  if a == b then return true end
  if a == nil or b == nil then return false end
  if type(a) == "table" and a.oid and type(b) == "table" and b.oid then return a.oid == b.oid end
  return Workspace.content(a) == Workspace.content(b)
end

local function point(j, label, kind)
  j.seq = j.seq + 1
  return { seq = j.seq, label = label, kind = kind, time = os.time() }
end

local function change(j, path, before, after, actor, observation)
  if same(before, after) then return end
  local label = actor .. "  " .. path
  local e = observation and { seq = observation.seq, time = observation.time, label = label, kind = "edit" }
    or point(j, label, "edit")
  e.path, e.before, e.after, e.actor = path, before, after, actor
  local history = j.paths[path] or {}
  history[#history + 1] = e
  j.paths[path] = history
  j.events[#j.events + 1] = e
end

local function sync(j)
  Observe.flush()
  local old = j.scan
  local scan = Workspace.scan(j.root, old and old.disk)
  if old then
    -- A scan observes one workspace state. Independent paths discovered
    -- together share its sequence, even if the filesystem returns them unordered.
    local observation = point(j, nil, "scan")
    local function observe(path)
      change(j, path, old.files[path], scan.files[path], "unknown", observation)
    end
    local objects = {}
    for path, a in pairs(old.files) do
      local b = scan.files[path]
      if type(a) == "table" and a.oid and type(b) == "string" then objects[#objects + 1] = a end
      if type(b) == "table" and b.oid and type(a) == "string" then objects[#objects + 1] = b end
    end
    require("weave.review.git").prefetch(objects)
    for path in pairs(old.files) do observe(path) end
    for path in pairs(scan.files) do if old.files[path] == nil then observe(path) end end
    for _, name in ipairs(vim.fn.sort(vim.tbl_keys(vim.tbl_extend("force", old.heads, scan.heads)))) do
      if old.heads[name] ~= scan.heads[name] then
        local id = scan.heads[name]
        local label = ("Git %s  %s"):format(name, id and id:sub(1, 10) or "(no HEAD)")
        j.events[#j.events + 1] = { seq = observation.seq, time = observation.time, kind = "git", label = label }
      end
    end
  end
  j.scan = scan
end

local function start(s)
  local j = journals[s.root] or { root = s.root, seq = 0, paths = {}, events = {},
    owners = setmetatable({}, { __mode = "k" }) }
  sync(j)
  journals[s.root], s.journal, j.owners[s] = j, j, true
  s.start = point(j, s.start_label or "Session start", "start")
  s.selected, s.marks, s.turn, s.error = s.start, { s.start }, 0, nil
  start_observer()
end

local function state(root)
  return { root = vim.fs.normalize(root), refs = {}, include_git = Config.review.include_git }
end

function M.new(root)
  local s = state(root)
  start(s)
  return s
end

function M.timeline(s)
  local rows = vim.list_slice(s.marks)
  for _, e in ipairs(s.journal.events) do
    if e.seq > s.start.seq and (e.kind ~= "git" or s.include_git or e == s.selected) then rows[#rows + 1] = e end
  end
  table.sort(rows, function(a, b)
    if a.seq == b.seq then return a.label < b.label end
    return a.seq > b.seq
  end)
  return rows
end

function M.choose(s, selected)
  assert(not s.closed and vim.tbl_contains(M.timeline(s), selected), "Point is outside this session")
  s.selected, s.refs, s.session_base = selected, {}, true
end

function M.bookmark(s, name)
  assert(name and vim.trim(name) ~= "", "Checkpoint needs a name")
  local mark = { seq = s.selected.seq, time = s.selected.time, label = name, kind = "checkpoint" }
  s.marks[#s.marks + 1] = mark
  s.selected = mark
  return mark
end

function M.checkpoint(s, name)
  assert(not s.closed, "Review conversation has closed")
  if not s.journal then start(s) else sync(s.journal) end
  local mark = point(s.journal, name or "Checkpoint", "checkpoint")
  s.marks[#s.marks + 1] = mark
  M.choose(s, mark)
  return mark
end

local function joined(value)
  if type(value) ~= "table" or value == Workspace.unavailable then return value end
  return #value > 0 and table.concat(value, "\n") .. "\n" or ""
end

local function record(j, abs, before, after, actor)
  local path = vim.fs.relpath(j.root, abs)
  if not path then return end
  local previous = j.scan.files[path]
  change(j, path, previous, before, "unknown")
  change(j, path, before, after, actor)
  j.scan.files[path] = after
end

function M.record(s, path, before, after, actor)
  record(s.journal, path, joined(before), joined(after), actor)
end

function M.session_name(entry)
  if not entry then return "Standalone" end
  local data = entry.session:get_store().state
  local title = entry.name or (data and data.meta and data.meta.title)
  if not title or title == "" then
    for _, item in ipairs(data and data.entries or {}) do
      if item.kind == "user" and item.text and item.text ~= "" then
        title = vim.fn.strcharpart(item.text, 0, 48)
        break
      end
    end
  end
  return ("#%s%s"):format(entry.key or "?", title and title ~= "" and (" " .. title:gsub("%s+", " ")) or "")
end

local function mark_turn(s, event)
  if not s.journal then return end
  if event.kind == "turn_started" or event.kind == "turn_finished" then
    sync(s.journal)
    local label = "After turn "
    if event.kind == "turn_started" then s.turn = s.turn + 1; label = "Before turn " end
    s.marks[#s.marks + 1] = point(s.journal, label .. s.turn, "turn")
  end
end

function M.watch(entry)
  local s = state(entry.session:permissions().project_root())
  s.entry = entry
  sessions[entry.session:get_store()] = s
  if Config.review.capture_on_start then
    local ok, err = pcall(start, s)
    if not ok then s.error = tostring(err); s.start_label = "Capture start" end
  else
    s.start_label = "Capture start"
  end
  if entry.session.subscribe_events then
    s.unsubscribe = entry.session:subscribe_events(function(e) mark_turn(s, e) end)
  end
end

function M.forget(entry)
  local store = entry.session:get_store()
  local s = sessions[store]
  if s then
    s.closed = true
    if s.unsubscribe then s.unsubscribe() end
    local j = s.journal
    if j then
      j.owners[s] = nil
      if not next(j.owners) then journals[s.root] = nil end
    end
    sessions[store] = nil
  end
  if not next(sessions) and not next(standalone) then Observe.stop() end
end

function M.reset(store)
  local previous = sessions[store]
  if previous then M.forget(previous.entry); M.watch(previous.entry) end
end

function M.for_session(entry)
  if entry then
    local s = assert(sessions[entry.session:get_store()], "Review session has closed")
    if not s.journal then start(s) end
    return s
  end
  local root = vim.fs.normalize(vim.fn.getcwd())
  if not standalone[root] then
    local s = state(root)
    s.start_label = "Review start"
    start(s)
    standalone[root] = s
  end
  return standalone[root]
end

local function eligible(path)
  for root in pairs(journals) do if vim.fs.relpath(root, path) then return true end end
  return false
end

-- An observed preimage can fill an unread checkpoint only while it still
-- identifies the same disk version. Otherwise retain the gap in the history.
local function remember(abs, before)
  for root, j in pairs(journals) do
    local path = vim.fs.relpath(root, abs)
    if path and j.scan.files[path] == Workspace.unavailable and Workspace.unchanged(abs, j.scan.disk[path]) then
      j.scan.files[path] = before
      j.scan.disk[path].value = before
    end
  end
end

function M.agent_edit(path, old, new, session)
  local owner = session and sessions[session:get_store()]
  local actor = owner and owner.entry.key and ("Agent " .. M.session_name(owner.entry)) or "agent"
  for _, j in pairs(journals) do record(j, path, joined(old), joined(new), actor) end
end

-- Read exact bytes at the write boundary, including a missing preimage on
-- creation and a missing final newline. A failed write never emits the edit.
function M.before_write(path, buf, session)
  if not path or path == "" or not eligible(path) then return end
  Observe.flush()
  local function contents()
    if buf and vim.api.nvim_buf_is_loaded(buf) then
      if vim.bo[buf].modified or vim.uv.fs_stat(path) then return Workspace.buffer(buf) end
      return nil
    end
    return Workspace.read(path)
  end
  local function read_version()
    local ok, value = pcall(contents)
    if ok then return value end
    return Workspace.unavailable
  end
  local before = read_version()
  remember(path, before)
  return function() M.agent_edit(path, before, read_version(), session) end
end

start_observer = function()
  Observe.start(eligible, function(path, before, after, actor)
    for _, j in pairs(journals) do record(j, path, before, after, actor) end
  end, remember)
end

-- Count changed lines against the same base used to display the unified diff.
local function line_counts(before, after)
  if before == Workspace.unavailable or after == Workspace.unavailable then return nil, nil end
  local added, deleted = 0, 0
  for _, hunk in ipairs(diff(before, after, { result_type = "indices" })) do
    added = added + hunk[4]
    deleted = deleted + hunk[2]
  end
  return added, deleted
end

function M.refresh(s)
  assert(not s.closed, "Review conversation has closed")
  local j = assert(s.journal, s.error)
  sync(j)
  local current, bases, checkpoints, histories, git_paths = {}, {}, {}, {}, {}
  for path, history in pairs(j.paths) do
    local events = {}
    for _, e in ipairs(history) do
      if e.seq > s.selected.seq then events[#events + 1] = e end
    end
    if #events > 0 then
      current[path], bases[path] = j.scan.files[path], events[1].before
      checkpoints[path], histories[path] = bases[path], events
    end
  end
  local repos = s.include_git and require("weave.review.git").overlay(s, j.scan, current, bases, git_paths) or {}
  local files, objects = {}, {}
  local candidates = vim.tbl_extend("force", bases, current)
  for path in pairs(candidates) do
    local a, b = bases[path], current[path]
    if type(a) ~= "table" or type(b) ~= "table" or a.oid ~= b.oid then
      if type(a) == "table" then objects[#objects + 1] = a end
      if type(b) == "table" then objects[#objects + 1] = b end
    end
  end
  require("weave.review.git").prefetch(objects)
  for path in pairs(candidates) do
    if not same(bases[path], current[path]) then
      local a, b = Workspace.content(bases[path]), Workspace.content(current[path])
      if a ~= false and b ~= false then
        local checkpoint = histories[path] and checkpoints[path]
        if not histories[path] then checkpoint = b end
        local added, deleted = line_counts(a, b)
        files[path] = { path = path, before = a, after = b, added = added, deleted = deleted, checkpoint = Workspace.content(checkpoint),
          git = git_paths[path], events = histories[path] or {} }
      end
    end
  end
  local paths = vim.tbl_keys(files)
  table.sort(paths)
  s.latest = { files = files, paths = paths, repos = repos }
  return s.latest
end

-- Carry surviving original line identities forward, so one hunk can report
-- different contributors for the lines removed and the lines inserted.
local function attribution(file)
  -- Keep line identities across line-ending changes. The patch uses the original bytes.
  local function line_text(text)
    text = Workspace.content(text)
    if type(text) ~= "string" then return "" end
    text = text:gsub("\r\n", "\n")
    if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
    return text
  end
  local previous, live, removed = line_text(file.before), {}, {}
  local count = select(2, previous:gsub("\n", ""))
  for i = 1, count do live[i] = { original = i } end
  local function advance(content, actor)
    content = line_text(content)
    if content == previous then return end
    local next_lines, cursor = {}, 1
    for _, h in ipairs(diff(previous, content, { result_type = "indices" })) do
      local first = h[1] + (h[2] == 0 and 1 or 0)
      while cursor < first do next_lines[#next_lines + 1] = live[cursor]; cursor = cursor + 1 end
      for _ = 1, h[2] do
        local old = live[cursor]
        if old and old.original then removed[old.original] = actor end
        cursor = cursor + 1
      end
      for _ = 1, h[4] do next_lines[#next_lines + 1] = { actor = actor } end
    end
    for i = cursor, #live do next_lines[#next_lines + 1] = live[i] end
    previous, live = content, next_lines
  end
  advance(file.checkpoint, file.git and "Git only" or "unknown")
  for _, e in ipairs(file.events) do advance(e.before, "unknown"); advance(e.after, e.actor) end
  advance(file.after, "unknown")
  return live, removed
end

function M.rows(file)
  if file.before == Workspace.unavailable or file.after == Workspace.unavailable then
    return { { text = "Earlier version unavailable" } }
  end
  local patch = diff(file.before, file.after, { result_type = "unified", ctxlen = 3 })
  local added, removed = attribution(file)
  local rows, header, old, new = {}
  for text in patch:gmatch("([^\n]+)\n?") do
    local row = { text = text }
    if vim.startswith(text, "@@") then
      old, new = text:match("^@@ %-(%d+)[^ ]* %+(%d+)")
      old, new = tonumber(old), tonumber(new)
      header = #rows + 1
      row.heading = true
    elseif vim.startswith(text, "+") then
      row.new, row.actor = new, added[new] and added[new].actor or "unknown"
      new = new + 1
    elseif vim.startswith(text, "-") then
      row.old, row.actor, row.edit_line = old, removed[old] or "unknown", math.max(new, 1)
      old = old + 1
    elseif vim.startswith(text, " ") then
      row.old, row.new = old, new
      old, new = old + 1, new + 1
    end
    if row.actor and not rows[header].edit_line then
      -- Widget mode lands on the header. Skip leading context on the way to the editor.
      rows[header].edit_line = row.new or row.edit_line
    end
    row.header = header
    rows[#rows + 1] = row
  end
  if #rows == 0 then
    rows[1] = { text = file.before == nil and "Created empty file" or "Deleted empty file", heading = true, header = 1 }
  end
  return rows
end

return M
