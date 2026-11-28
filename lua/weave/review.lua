local Workspace = require("weave.review.workspace")
local Observe = require("weave.review.observe")
local Config = require("weave.config")
local M = {}
local sessions = setmetatable({}, { __mode = "k" })
local standalone = {}
local start_observer
local function diff(before, after, opts) return vim.text.diff(before or "", after or "", opts) end

function M.new(root)
  Observe.flush()
  local state = { root = vim.fs.normalize(root), events = {}, refs = {}, include_git = Config.review.include_git }
  state.baseline = Workspace.snapshot(state.root)
  return state
end

function M.checkpoint(s)
  Observe.flush()
  local fresh = Workspace.snapshot(s.root)
  s.baseline, s.events, s.error = fresh, {}, nil
  start_observer()
end

local function joined(lines)
  if type(lines) ~= "table" then return lines end
  return #lines > 0 and table.concat(lines, "\n") .. "\n" or ""
end

function M.record(s, abs, before, after, actor)
  local path = abs and vim.fs.relpath(s.root, abs)
  if not path then return end
  local history = s.events[path] or {}
  history[#history + 1] = { before = joined(before), after = joined(after), actor = actor }
  s.events[path] = history
end

function M.watch(entry)
  local root = entry.session:permissions().project_root()
  local state = { root = root, events = {}, refs = {}, include_git = Config.review.include_git }
  if Config.review.capture_on_start then
    local ok, result = pcall(M.new, root)
    if ok then state = result else state.error = tostring(result) end
  end
  state.entry = entry
  sessions[entry.session:get_store()] = state
  start_observer()
end

function M.reset(store)
  local previous = sessions[store]
  if previous then
    previous.closed = true
    M.watch(previous.entry)
  end
end

function M.for_session(entry)
  if entry then
    local s = sessions[entry.session:get_store()]
    if not s.baseline and not s.error then M.checkpoint(s) end
    return s
  end
  local root = vim.fs.normalize(vim.fn.getcwd())
  if not standalone[root] then
    standalone[root] = M.new(root)
    start_observer()
  end
  return standalone[root]
end

function M.forget(entry)
  local s = sessions[entry.session:get_store()]
  if s then s.closed = true end
  sessions[entry.session:get_store()] = nil
  if not next(sessions) and not next(standalone) then Observe.stop() end
end

local function each_state(fn)
  for _, s in pairs(sessions) do if s.baseline then fn(s) end end
  for _, s in pairs(standalone) do fn(s) end
end

function M.agent_edit(path, old, new)
  each_state(function(s) M.record(s, path, old, new, "agent") end)
end

start_observer = function()
  Observe.start(function(path)
    local found = false
    each_state(function(s) if vim.fs.relpath(s.root, path) then found = true end end)
    return found
  end, function(path, before, after, actor)
    each_state(function(s) M.record(s, path, before, after, actor) end)
  end)
end

function M.refresh(s)
  assert(s.baseline, s.error)
  Observe.flush()
  local current = Workspace.snapshot(s.root)
  local bases, git_paths = vim.tbl_extend("force", {}, s.baseline), {}
  local repos = s.include_git and require("weave.review.git").overlay(s, current, bases, git_paths) or {}
  local files = {}
  for path in pairs(vim.tbl_extend("force", bases, current)) do
    local a, b = bases[path], current[path]
    if a ~= b and a ~= false and b ~= false then
      files[path] = { path = path, before = a, after = b, checkpoint = s.baseline[path],
        git = git_paths[path], events = vim.list_slice(s.events[path] or {}) }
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
  -- Tool receipts carry lines. Match line identities independently of their
  -- CRLF/LF terminator; the displayed patch still uses the original bytes.
  local function line_text(text)
    text = (text or ""):gsub("\r\n", "\n")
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
      row.old, row.actor = old, removed[old] or "unknown"
      old = old + 1
    elseif vim.startswith(text, " ") then
      row.old, row.new = old, new
      old, new = old + 1, new + 1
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
