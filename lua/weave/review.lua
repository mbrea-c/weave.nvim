local Workspace = require("weave.review.workspace")
local Observe = require("weave.review.observe")
local Config = require("weave.config")
local Async = require("weave.review.async")
local Ignore = require("weave.review.ignore")
local GitIgnore = require("weave.review.gitignore")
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
  if not observation and same(before, after) then return end
  local label = actor .. "  " .. path
  local e = observation and { seq = observation.seq, time = observation.time, label = label, kind = "edit" }
    or point(j, label, "edit")
  e.path, e.before, e.after, e.actor = path, before, after, actor
  local history = j.paths[path] or {}
  history[#history + 1] = e
  j.paths[path] = history
  j.events[#j.events + 1] = e
end

local function capture(j, req)
  local old = j.scan
  local scan = Workspace.scan(j.root, old, req, j.ignore)
  local function omitted(path)
    return scan.files[path] == nil and not scan.missing_tracked[path] and req.gitignore.ignored(path)
  end
  local removed, hidden_repos = {}, {}
  for name in pairs(old.heads) do
    if name ~= "." and scan.heads[name] == nil and req.gitignore.ignored(name, true) then hidden_repos[name] = true end
  end
  for path in pairs(j.paths) do
    Async.slice()
    if omitted(path) then removed[path] = true end
  end
  if old.initialized then
    local objects = {}
    for path, a in pairs(old.files) do
      Async.slice()
      local b = scan.files[path]
      if type(a) == "table" and a.oid and type(b) == "string" then objects[#objects + 1] = a end
      if type(b) == "table" and b.oid and type(a) == "string" then objects[#objects + 1] = b end
    end
    require("weave.review.git").prefetch(objects)
    local changes = {}
    local function compare(path)
      local a, b = old.files[path], scan.files[path]
      if req.protected[path] or omitted(path) then return end
      local unread_edit = a == Workspace.unavailable and b == a and old.disk[path] and scan.disk[path]
        and old.disk[path].signature ~= scan.disk[path].signature
      if unread_edit or not same(a, b) then
        changes[#changes + 1] = { path = path, before = a, after = b }
      end
    end
    for path in pairs(old.files) do Async.slice(); compare(path) end
    for path in pairs(scan.files) do
      Async.slice()
      if old.files[path] == nil then compare(path) end
    end
    -- Publish only after all fallible I/O has finished. A recorded write can
    -- supersede even a path we compared near the beginning of the scan.
    for _, edit in ipairs(changes) do
      if not req.protected[edit.path] then change(j, edit.path, edit.before, edit.after, "unknown", req.point) end
    end
    for name in pairs(vim.tbl_extend("force", old.heads, scan.heads)) do
      if not hidden_repos[name] and old.heads[name] ~= scan.heads[name] then
        local id = scan.heads[name]
        local label = ("Git %s  %s"):format(name, id and id:sub(1, 10) or "(no HEAD)")
        j.events[#j.events + 1] = { seq = req.point.seq, time = req.point.time, kind = "git", label = label, repo = name }
      end
    end
  end
  for path, recorded in pairs(req.protected) do
    scan.files[path], removed[path] = recorded.value, nil
  end
  -- A file leaving review because of a new rule should also leave the timeline.
  if next(removed) or next(hidden_repos) then
    for path in pairs(removed) do j.paths[path] = nil end
    local function visible(event) return not (removed[event.path] or hidden_repos[event.repo]) end
    j.events = vim.tbl_filter(visible, j.events)
    for owner in pairs(j.owners) do
      local selected = owner.selected
      if selected and not visible(selected) then
        local mark = { kind = "checkpoint", label = "Selected checkpoint", seq = selected.seq, time = selected.time }
        owner.selected, owner.marks[#owner.marks + 1] = mark, mark
      end
    end
  end
  j.scan = scan
end

local function process(j)
  local req = j.queue[1]
  if not req then return end
  Async.run(function()
    if next(j.owners) then capture(j, req) end
  end, function(ok, err)
    if not ok then
      for path, recorded in pairs(req.protected) do j.scan.files[path] = recorded.value end
    end
    req.done, req.buffers, req.protected = true, nil, nil
    if ok then j.error = nil else req.error, j.error = err, err end
    table.remove(j.queue, 1)
    for _, wake in ipairs(req.waiters) do wake() end
    req.waiters = nil
    if not ok and next(j.owners) then vim.notify("weave: workspace capture failed: " .. err, vim.log.levels.ERROR) end
    if j.queue[1] then vim.schedule(function() process(j) end) end
  end)
end

local function request(j)
  local views = {}
  Observe.refresh(views)
  Observe.flush()
  local sec, usec = vim.uv.gettimeofday()
  local req = { point = point(j, nil, "scan"), at = { sec = sec, nsec = usec * 1000 }, protected = {}, waiters = {} }
  req.buffers, j.buffer_cache = Workspace.buffers(j.root, j.ignore, j.buffer_cache, views[j] or j.gitignore.view())
  req.gitignore = j.gitignore.view(true)
  j.queue[#j.queue + 1] = req
  if #j.queue == 1 then vim.schedule(function() process(j) end) end
  return req
end

local function wait(req)
  if not req then return end
  if not req.done then Async.wait(function(done) req.waiters[#req.waiters + 1] = done end) end
  if req.error then error(req.error) end
end

function M.await(s)
  local j = s.journal
  wait(j.queue[#j.queue])
  if j.error then error(j.error) end
end

local function start(s)
  local j = journals[s.root] or { root = s.root, seq = 0, paths = {}, events = {}, queue = {}, buffer_cache = {},
    ignore = Ignore.new(s.root, Config.review.ignore), gitignore = GitIgnore.new(s.root), scan = { files = {}, disk = {}, heads = {} },
    owners = setmetatable({}, { __mode = "k" }) }
  journals[s.root], s.journal, j.owners[s] = j, j, true
  request(j)
  s.start = point(j, s.start_label or "Session start", "start")
  s.selected, s.marks, s.turn, s.error = s.start, { s.start }, 0, nil
  start_observer()
end

local function state(root)
  return { root = vim.fs.normalize(vim.fn.fnamemodify(root, ":p")), refs = {}, include_git = Config.review.include_git }
end

function M.new(root)
  local s = state(root)
  start(s)
  M.await(s)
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
  if not s.journal then start(s) end
  wait(s.journal.queue[#s.journal.queue])
  local req = request(s.journal)
  local mark = point(s.journal, name or "Checkpoint", "checkpoint")
  wait(req)
  s.marks[#s.marks + 1] = mark
  M.choose(s, mark)
  return mark
end

local function joined(value)
  if type(value) ~= "table" or value == Workspace.unavailable then return value end
  return #value > 0 and table.concat(value, "\n") .. "\n" or ""
end

local function review_path(j, abs, views)
  local path = vim.fs.relpath(j.root, abs)
  if not path or j.ignore.ignores(path) then return end
  local view = views and views[j] or j.gitignore.view()
  if views then views[j] = view end
  if not view.ignored_file(path) then return path end
end

local function record(j, abs, before, after, actor)
  local path = review_path(j, abs)
  if not path then return end
  local active = j.queue[1]
  local previous = j.scan.files[path]
  local recorded = active and active.protected[path]
  if recorded then previous = recorded.value end
  for _, req in ipairs(j.queue) do req.protected[path] = { value = after } end
  if j.scan.initialized or previous ~= nil then change(j, path, previous, before, "unknown") end
  change(j, path, before, after, actor)
  if not active then j.scan.files[path] = after end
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
    request(s.journal)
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
    wait(s.journal.queue[#s.journal.queue])
    return s
  end
  local root = vim.fs.normalize(vim.fn.getcwd())
  if not standalone[root] then
    local s = state(root)
    s.start_label = "Review start"
    start(s)
    standalone[root] = s
  end
  local s = standalone[root]
  wait(s.journal.queue[#s.journal.queue])
  return s
end

local function eligible(path, views)
  for _, j in pairs(journals) do
    if review_path(j, path, views) then return true end
  end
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
  wait(j.queue[#j.queue])
  wait(request(j))
  local current, bases, checkpoints, histories, git_paths = {}, {}, {}, {}, {}
  for path, history in pairs(j.paths) do
    Async.slice()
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
    Async.slice()
    local unread_edit = histories[path] and bases[path] == Workspace.unavailable and current[path] == Workspace.unavailable
    if unread_edit or not same(bases[path], current[path]) then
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
