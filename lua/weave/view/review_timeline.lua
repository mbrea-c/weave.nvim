local ui = require("fibrous.inline.components")
local Float = require("weave.view.float")
local Review = require("weave.review")
local M = {}

local sources = { start = "Session", turn = "Session", checkpoint = "Checkpoint", git = "Git" }

-- Keep edits from the same day together until a turn, bookmark or Git event.
local function sections(state)
  local items, group = {}, nil
  for _, p in ipairs(Review.timeline(state)) do
    local day = os.date("%a, %d %b %Y", p.time)
    if p.kind == "edit" then
      if not group or group.day ~= day then
        group = { day = day, time = p.time, edits = {} }
        items[#items + 1] = group
      end
      group.edits[#group.edits + 1] = p
      if state.selected == p then group.open = true end
    else
      group = nil
      items[#items + 1] = { day = day, point = p }
    end
  end
  return items
end

local function event(p)
  if p.kind == "edit" then return p.path end
  if p.kind == "git" then return (p.label:gsub("^Git ", "")) end
  return p.label
end

local function visible_rows(items, query)
  local rows, last_day = {}, nil
  local needle = vim.fn.tolower(vim.trim(query))
  local function append(day, row)
    if day ~= last_day then
      rows[#rows + 1] = { heading = day }
      last_day = day
    end
    rows[#rows + 1] = row
  end
  local function append_point(day, p)
    local name = vim.fn.strtrans(event(p))
    local source = p.actor or sources[p.kind]
    local time = os.date("%H:%M", p.time)
    if needle ~= "" and not vim.fn.tolower(table.concat({ day, time, name, source }, " ")):find(needle, 1, true) then return end
    append(day, { key = p, name = name, source = source:match("^Agent #%d+") or source,
      time = time, indent = p.kind == "edit" and needle == "" })
  end
  for _, item in ipairs(items) do
    if item.point then
      append_point(item.day, item.point)
    else
      if needle == "" then
        local count = #item.edits
        append(item.day, { key = item, name = (item.open and "▾ " or "▸ ") .. count
          .. (count == 1 and " file edit" or " file edits"), time = os.date("%H:%M", item.time) })
      end
      if item.open or needle ~= "" then
        for _, p in ipairs(item.edits) do append_point(item.day, p) end
      end
    end
  end
  if #rows == 0 then rows[1] = { heading = "No matching points" } end
  return rows
end

local function field(value, width)
  if vim.api.nvim_strwidth(value) > width then
    value = vim.fn.printf("%.*S", width - 1, value) .. "…"
  end
  return vim.fn.printf("%-*S", width, value)
end

local function content(_, props)
  local width = math.min(72, Float.width())
  local source_width = width >= 38 and math.min(14, math.floor(width / 5)) or 0
  local show_time = width >= 23
  local event_width = math.max(1, width - 4 - (show_time and 7 or 0) - (source_width > 0 and source_width + 2 or 0))
  local children = {}
  for _, row in ipairs(props.rows) do
    local text, press
    if row.key then
      local applied = row.key == props.selected
      text = { { applied and " ✓ " or "   ", hl = "DiagnosticOk" } }
      if show_time then text[#text + 1] = { row.time .. "  ", hl = "Comment" } end
      local name = (row.indent and "  " or "") .. row.name
      text[#text + 1] = { field(name, event_width), hl = row.key.edits and "Comment"
        or row.key.kind == "checkpoint" and "Title" or applied and "Special" or nil }
      if source_width > 0 and row.source then
        text[#text + 1] = { "  " .. field(row.source, source_width), hl = "Comment" }
      end
      press = function() props.choose(row.key) end
    else
      text = { { " " .. row.heading, hl = "Directory" } }
    end
    children[#children + 1] = { comp = ui.label, props = { text = text, width = width,
      role = press and "button", on_press = press } }
  end
  return { comp = ui.col, children = children }
end

function M.open(v)
  if not v.refresh() or vim.api.nvim_get_current_tabpage() ~= v.tab then return end
  local state = v.state
  local items = sections(state)
  local query, app = "", nil
  local rows = visible_rows(items, query)
  local props = { rows = rows, selected = state.selected }

  local function focus(key)
    local first
    for i, row in ipairs(props.rows) do
      if row.key then
        first = first or i
        if row.key == key then first = i; break end
      end
    end
    vim.api.nvim_win_set_cursor(app.winid, { first or 1, 0 })
  end

  local function update(value, key)
    query, props.rows = value, visible_rows(items, value)
    app.set_props(props)
    vim.wo[app.winid][0].winbar = " Compare from" .. (value ~= "" and "   /" .. vim.fn.strtrans(value):gsub("%%", "%%%%") or "")
    focus(key)
  end

  function props.choose(key)
    if key.edits then
      key.open = not key.open
      update(query, key)
    else
      app.unmount()
      if v.released or state.closed then return end
      Review.choose(state, key)
      require("weave.review.async").action(v.refresh)()
    end
  end

  -- Keep the opening height while filtering and reserve a row for the winbar.
  app = Float.mount(content, props, {
    scroll_height = function(count) return math.max(#rows, count) + 1 end,
  })
  Float.chrome(app, { close = app.unmount, desc = "Close timeline" })
  vim.wo[app.winid][0].winbar = " Compare from"
  vim.wo[app.winid][0].cursorline = true
  vim.wo[app.winid][0].cursorlineopt = "line"
  vim.api.nvim_win_set_config(app.winid, { footer = { { " / filter   ↵ select   Esc close ", "Comment" } } })

  local function map(key, callback, desc)
    vim.keymap.set("n", key, callback, { buffer = app.bufnr, nowait = true, desc = desc })
  end
  local function browse(step)
    local line = vim.api.nvim_win_get_cursor(app.winid)[1]
    local remaining = vim.v.count1
    while props.rows[line + step] and remaining > 0 do
      line = line + step
      if props.rows[line].key then
        vim.api.nvim_win_set_cursor(app.winid, { line, 0 })
        remaining = remaining - 1
      end
    end
  end
  map("j", function() browse(1) end, "Next timeline entry")
  map("k", function() browse(-1) end, "Previous timeline entry")
  map("<Esc>", app.unmount, "Close timeline")
  map("/", function()
    local original = query
    local row = props.rows[vim.api.nvim_win_get_cursor(app.winid)[1]]
    local key = row and row.key
    local changed = vim.api.nvim_create_autocmd("CmdlineChanged", {
      pattern = "@", callback = function()
        if vim.api.nvim_win_is_valid(app.winid) then update(vim.fn.getcmdline(), key) end
      end,
    })
    local ok, value = pcall(vim.fn.input, { prompt = "Filter timeline: ", default = query, cancelreturn = "\027" })
    vim.api.nvim_del_autocmd(changed)
    if vim.api.nvim_win_is_valid(app.winid) then update(ok and value ~= "\027" and value or original, key) end
  end, "Filter timeline")
  focus(state.selected)
  return app
end

return M
