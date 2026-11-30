-- Two normal windows in a dedicated tab, each with its own Fibrous canvas.
local mount = require("fibrous.inline.mount")
local ui = require("fibrous.inline.components")
local Highlight = require("fibrous.doc.highlight")
local Snippet = require("fibrous.doc.snippet")
local action = require("weave.review.async").action
local Review = require("weave.review")
local Registry = require("weave.registry")
local Picker = require("weave.view.review_picker")
local Source = require("weave.view.review_source")
local Keys = require("weave.keys")
local M = {}
local by_buffer, by_tab = {}, {}

function M.current()
  return by_tab[vim.api.nvim_get_current_tabpage()]
end

local function label(text, hl, press)
  -- Keep each heading on one canvas row, including paths and checkpoint names with newlines.
  return { comp = ui.label, props = { text = vim.fn.strtrans(text), style = { text_hl = hl },
    role = press and "button", on_press = press } }
end

local function syntax_lines(text, lang)
  if type(text) ~= "string" then return end
  local ok, lines = pcall(Highlight.code_lines, text, lang)
  if ok then return lines end
end

local function review_rows(file)
  local rows = Review.rows(file)
  local ft = Snippet.lang_of({ ref = { path = file.path } })
  if ft and rows[1].header then
    local lang = vim.treesitter.language.get_lang(ft)
    local before = syntax_lines(file.before, lang)
    local after = syntax_lines(file.after, lang)
    for _, row in ipairs(rows) do
      row.syntax = (after and after[row.new]) or (before and before[row.old])
    end
  end
  return rows
end

local fills = { ["+"] = "DiffAdd", ["-"] = "DiffDelete" }
local signs = { ["+"] = "Added", ["-"] = "Removed" }

local function detail(_, props)
  local children = { label(props.path or "No changed files", "Title") }
  for _, row in ipairs(props.rows) do
    if row.old or row.new then
      local sign = row.text:sub(1, 1)
      local actor = row.actor and (row.actor:match("^Agent #%d+") or row.actor) or ""
      local text = { { ("%-9s "):format(actor), hl = "Comment" }, { sign, hl = signs[sign] } }
      vim.list_extend(text, row.syntax or { row.text:sub(2) })
      children[#children + 1] = { comp = ui.label, props = { text = text, style = { hl = fills[sign] } } }
    else
      children[#children + 1] = label(row.text, row.heading and "DiffText" or "Comment", row.heading and props.comment or nil)
    end
  end
  return { comp = ui.col, children = children }
end

local function file_groups(v)
  local groups, dirs = {}, {}
  local function repo_for(dir)
    if dirs[dir] ~= nil then return dirs[dir] end
    local repo
    if vim.uv.fs_stat(vim.fs.joinpath(v.state.root, dir, ".git")) then repo = dir
    elseif dir ~= "." then repo = repo_for(vim.fs.dirname(dir) or ".") end
    dirs[dir] = repo or false
    return repo
  end
  for _, path in ipairs(v.result.paths) do
    local dir = vim.fs.dirname(path) or "."
    local key = repo_for(dir) or dir
    groups[key] = groups[key] or {}
    table.insert(groups[key], path)
  end
  return groups
end

local status_colors = { A = "Added", D = "Removed", M = "Changed" }

local function file_row(v, path, name)
  local file = v.result.files[path]
  local status = file.before == nil and "A" or file.after == nil and "D" or "M"
  local added, deleted = "+" .. (file.added or "?"), "-" .. (file.deleted or "?")
  name = vim.fn.strtrans(name)
  return { comp = ui.label, props = {
    role = "button", on_press = function() v.select(path) end,
    fill = function(width)
      -- Reserve space for the status and counts before shortening a long path.
      local room = width - #added - #deleted - 4
      local display = name
      if vim.api.nvim_strwidth(display) > room then display = vim.fn.pathshorten(display) end
      if vim.api.nvim_strwidth(display) > room then
        local ellipsis = "…"
        local keep = room - vim.api.nvim_strwidth(ellipsis)
        display = keep >= 0 and vim.fn.printf("%.*S", keep, display) .. ellipsis or ""
      end
      return {
        { status .. " ", hl = status_colors[status] }, { display, hl = path == v.path and "Title" or nil },
        { " " .. added, hl = "Added" }, { " " .. deleted, hl = "Removed" },
      }
    end,
  } }
end

local function sidebar(_, props)
  local v = props.view
  local children = {
    label("Workspace review", "Title"),
    label("Session " .. v.owner_name, "Directory", v.can_switch and v.choose_session or nil),
    label("Compare from… " .. v.state.selected.label, "Special", action(v.choose_point)),
    label("Checkpoint now", "Special", action(v.checkpoint)),
    label("Name selected point…", "Special", v.name_point),
    label("Refresh", "Special", action(v.refresh)),
    { comp = ui.checkbox, props = {
      label = "Include Git changes", checked = v.state.include_git, on_toggle = action(v.toggle_git),
    } },
  }
  v.file_at_row = {}
  local groups, repos = file_groups(v), {}
  for _, repo in ipairs(v.result.repos) do
    repos[repo.name] = repo
    groups[repo.name] = groups[repo.name] or {}
  end
  for _, name in ipairs(vim.fn.sort(vim.tbl_keys(groups))) do
    local repo = repos[name]
    if repo then
      children[#children + 1] = label(name .. "  " .. (repo.ref == ":checkpoint" and "Session point" or repo.ref or "Choose Git base"), "Directory",
        function() v.choose_base(repo) end)
    else
      children[#children + 1] = label(name, "Directory")
    end
    for _, path in ipairs(groups[name]) do
      local short = name == "." and path or path:sub(#name + 2)
      children[#children + 1] = file_row(v, path, short)
      v.file_at_row[#children] = path
    end
  end
  return { comp = ui.col, children = children }
end

function M.open(state)
  local current = M.current()
  local source_tab = current and current.source_tab or vim.api.nvim_get_current_tabpage()
  if state.view and vim.api.nvim_tabpage_is_valid(state.view.tab) then
    state.view.source_tab = source_tab
    vim.api.nvim_set_current_tabpage(state.view.tab)
    return state.view
  end
  local opening_tab = vim.api.nvim_get_current_tabpage()
  local result = Review.refresh(state)
  if state.closed or opening_tab ~= vim.api.nvim_get_current_tabpage() then return end
  if state.view then return state.view end
  local v = { state = state, result = result, rows = {}, source_tab = source_tab }
  local function session_label()
    local name = Review.session_name(state.entry)
    local can_switch = #Registry.list() > (state.entry and not state.closed and 1 or 0)
    if state.closed then name = name .. " (closed)" end
    if name == v.owner_name and can_switch == v.can_switch then return end
    v.owner_name, v.can_switch = name, can_switch
    if v.list then v.list.set_props({ view = v }) end
  end
  session_label()
  vim.cmd.tabnew()
  v.tab = vim.api.nvim_get_current_tabpage()
  if state.entry then require("weave.registry").select(state.entry.key, v.tab) end
  local left = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  local right = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(left, math.max(12, math.min(40, math.floor(vim.o.columns / 3))))
  local function cleanup()
    if v.released then return end
    v.released = true
    if v.unsubscribe then v.unsubscribe() end
    if state.view == v then state.view = nil end
    by_tab[v.tab] = nil
    if v.detail then by_buffer[v.detail.bufnr] = nil end
    -- Closing either pane with :q releases its sibling, even in a background tab.
    for _, pane in pairs({ v.detail, v.list }) do
      if vim.api.nvim_win_is_valid(pane.winid) and vim.api.nvim_win_get_buf(pane.winid) == pane.bufnr then
        pane.unmount()
        if vim.api.nvim_win_is_valid(pane.winid) then pcall(vim.api.nvim_win_close, pane.winid, false) end
      end
    end
  end
  function v.close()
    if vim.api.nvim_tabpage_is_valid(v.tab) then
      vim.api.nvim_set_current_tabpage(v.tab)
      if #vim.api.nvim_list_tabpages() > 1 then vim.cmd.tabclose()
      end
    end
    cleanup()
  end
  local function comment() require("weave.feedback").comment_line() end
  function v.select(path)
    local changed = v.path ~= path
    v.path = path
    v.rows = path and review_rows(v.result.files[path]) or {}
    v.detail.set_props({ path = path, rows = v.rows, comment = comment })
    if changed then vim.api.nvim_win_set_cursor(v.detail.winid, { 1, 0 }) end
    v.list.set_props({ view = v })
  end
  function v.refresh()
    local request = {}
    v.refresh_request = request
    local ok, result = pcall(Review.refresh, state)
    if v.released or state.closed then return false end
    if v.refresh_request ~= request then return true end
    if not ok then vim.notify(tostring(result), vim.log.levels.ERROR); return false end
    v.result = result
    v.select(result.files[v.path] and v.path or result.paths[1])
    return true
  end
  function v.toggle_git()
    state.include_git = not state.include_git
    if not v.refresh() then state.include_git = not state.include_git end
  end
  function v.choose_base(repo) return Picker.commits(v, repo) end
  function v.choose_session() return Picker.sessions(v) end
  function v.choose_point() return require("weave.view.review_timeline").open(v) end
  function v.checkpoint()
    if state.closed then return end
    Review.checkpoint(state)
    v.refresh()
  end
  function v.name_point()
    local selected = state.selected
    vim.ui.input({ prompt = "Checkpoint name: " }, action(function(name)
      if v.released or state.closed or selected ~= state.selected or not name or vim.trim(name) == "" then return end
      Review.bookmark(state, vim.trim(name))
      v.refresh()
    end))
  end
  local ok, err = pcall(function()
    v.detail = mount.buffer(detail, { rows = {} }, { winid = right, mode = "scroll", on_unmount = cleanup })
    v.list = mount.buffer(sidebar, { view = v }, { winid = left, mode = "scroll", on_unmount = cleanup })
    state.view, by_buffer[v.detail.bufnr], by_tab[v.tab] = v, v, v
    vim.api.nvim_buf_set_name(v.list.bufnr, "weave://review/" .. v.tab .. "/files")
    vim.api.nvim_buf_set_name(v.detail.bufnr, "weave://review/" .. v.tab .. "/diff")
    vim.b[v.detail.bufnr].weave_diff_review = true
    v.select(v.result.paths[1])
    for _, pane in ipairs({ v.list, v.detail }) do
      vim.keymap.set("n", "q", v.close, { buffer = pane.bufnr, desc = "Close workspace review" })
      vim.keymap.set("n", "r", action(v.refresh), { buffer = pane.bufnr, desc = "Refresh workspace review" })
    end
    Keys.map(v.list.bufnr, "review_edit", function()
      local path = v.file_at_row[vim.api.nvim_win_get_cursor(v.list.winid)[1]]
      if path then
        if v.path ~= path then v.select(path) end
        Source.open(v, v.result.files[path], v.rows[1].edit_line or 1)
      end
    end)
    Keys.map(v.detail.bufnr, "review_edit", function()
      local index = math.max(1, vim.api.nvim_win_get_cursor(v.detail.winid)[1] - 1)
      local row = v.rows[index]
      if row then
        local header = v.rows[row.header]
        Source.open(v, v.result.files[v.path], row.new or row.edit_line or (header and header.edit_line) or 1)
      end
    end)
    vim.keymap.set("n", "c", comment, { buffer = v.detail.bufnr, desc = "Comment on diff" })
    vim.keymap.set("x", "c", function() require("weave.feedback").comment_selection() end,
      { buffer = v.detail.bufnr, desc = "Comment on selected diff lines" })
    v.unsubscribe = Registry.subscribe(session_label)
    vim.api.nvim_set_current_win(left)
  end)
  if not ok then v.close(); error(err) end
  return v
end

-- UI rows have a title offset. A header selects its entire hunk. Always
-- capture the underlying diff text, even if a long line is clipped on screen.
function M.capture(buf, range)
  local v = by_buffer[buf]
  if not v or v.state.closed then return nil, "review conversation is no longer open" end
  local first, last = range.lnum - 1, (range.end_lnum or range.lnum) - 1
  local row = v.rows[first]
  if not row or not row.header or not v.rows[last] then return nil, "select a diff hunk or changed lines" end
  if row.heading and first == last then
    while v.rows[last + 1] and not v.rows[last + 1].heading do last = last + 1 end
  end
  local quote, old, new = {}, {}, {}
  for i = first, last do
    local r = v.rows[i]
    quote[#quote + 1] = r.text
    if r.old then old[#old + 1] = r.old end
    if r.new then new[#new + 1] = r.new end
  end
  local function span(nums)
    if #nums == 0 then return "-" end
    if #nums == 1 then return tostring(nums[1]) end
    return nums[1] .. "-" .. nums[#nums]
  end
  local file = v.result.files[v.path]
  local owner = v.state.entry and v.state.entry.session:get_store()
  return { quote = quote, owner = owner, history = owner and owner:transcript(),
    review = { state = v.state, path = v.path, before = file.before, after = file.after,
      first = first, last = last, location = ("%s (old %s, new %s)"):format(v.path, span(old), span(new)) } }
end

function M.locate(c)
  local d = c.review
  local v = d.state.view
  local file = v and v.result.files[d.path]
  if file and file.before == d.before and file.after == d.after and v.path == d.path then
    return v.detail, d.first + 1, d.last + 1
  end
end

function M.goto_comment(c)
  local d = c.review
  if d.state.closed or c._owner and c._owner:transcript() ~= c._history then return false end
  local v = M.open(d.state)
  local file = v.result.files[d.path]
  if not file or file.before ~= d.before or file.after ~= d.after then return false end
  v.select(d.path)
  vim.api.nvim_set_current_win(v.detail.winid)
  vim.api.nvim_win_set_cursor(v.detail.winid, { d.first + 1, 0 })
  return true
end

return M
