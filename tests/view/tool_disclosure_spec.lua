local mount = require("fibrous.inline.mount")
local targets = require("fibrous.targets")
local mousemove = require("fibrous.inline.mousemove")
local SessionStore = require("weave.session_store")
local Prefs = require("weave.view.prefs")
local Theme = require("weave.view.theme")
local ToolCall = require("weave.view.tool_call")
local Transcript = require("weave.view.transcript")

local function lines(app)
  return vim.api.nvim_buf_get_lines(app.bufnr, 0, -1, false)
end

local function move(app, row, col)
  vim.api.nvim_set_current_win(app.winid)
  vim.api.nvim_win_set_cursor(app.winid, { row, col })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = app.bufnr })
end

local function press(key)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "xt", false)
end

-- Only the headless pointer is stubbed; routing and activation are real.
local function click(app, row, col)
  mousemove._getmousepos = function()
    return { winid = app.winid, line = row, column = col + 1, coladd = 0,
      screenrow = 100 + row, screencol = 100 + col }
  end
  mousemove._on_move()
  move(app, row, col)
  vim.fn.maparg("<LeftRelease>", "n", false, true).callback()
end

local function highlighted(app, group, col, end_col, row)
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(app.bufnr, -1, 0, -1, { details = true })) do
    if mark[2] == (row or 1) - 1 and mark[4].hl_group == group and mark[3] <= col and mark[4].end_col >= end_col then
      return true
    end
  end
  return false
end

describe("tool-call disclosure control", function()
  local apps, saved_mouse, restore_cursor
  before_each(function()
    restore_cursor = require("tests.free_cursor")()
    apps, saved_mouse = {}, mousemove._getmousepos
    ToolCall.reset()
  end)
  after_each(function()
    for _, app in ipairs(apps) do app.unmount() end
    restore_cursor()
    mousemove._getmousepos = saved_mouse
    ToolCall.reset()
  end)

  local function open(status, title, width)
    local store = SessionStore:new()
    store:upsert_tool_call({ tool_call_id = "t1", kind = "execute", argument = title or "list files",
      status = status == "awaiting_permission" and "in_progress" or status, input = { command = "ls" } })
    if status == "awaiting_permission" then
      store:enqueue_permission({ request = { toolCall = { toolCallId = "t1" }, options = {} }, respond = function() end })
    end
    local prefs = Prefs:new()
    prefs:set("collect_tool_calls", false)
    local app = mount.floating(Transcript.Transcript, { store = store, prefs = prefs },
      { width = width or 60, height = 20, mode = "scroll" })
    apps[#apps + 1] = app
    return app, store, prefs
  end

  it("uses ASCII plus/minus controls while retaining every status color", function()
    for _, status in ipairs({ "pending", "in_progress", "completed", "failed", "awaiting_permission" }) do
      local app, store = open(status)
      assert.truthy(lines(app)[1]:find(" [+] ", 1, true), status)
      assert.is_true(highlighted(app, Theme.HEADER_HL[status], 1, 4), status)
      for _, circle in ipairs({ "○", "◐", "●", "✗" }) do assert.is_nil(lines(app)[1]:find(circle, 1, true)) end
      store:toggle_tool_call("t1")
      assert.truthy(lines(app)[1]:find(" [-] ", 1, true), status)
      app.unmount()
    end
  end)

  it("toggles only on the icon, not the padding, tag, or title, in either state", function()
    local app, store = open("completed")
    local header = lines(app)[1]
    for _, col in ipairs({ 0, header:find("[execute]", 1, true) - 1, header:find("list files", 1, true) - 1 }) do
      click(app, 1, col)
      assert.falsy(store.state.expanded.t1)
    end
    click(app, 1, 1)
    assert.is_true(store.state.expanded.t1)
    click(app, 1, header:find("list files", 1, true) - 1)
    assert.is_true(store.state.expanded.t1)
    click(app, 1, 1)
    assert.falsy(store.state.expanded.t1)
  end)

  it("does not toggle from a wrapped title continuation", function()
    local app, store = open("completed", ("long command argument "):rep(4), 28)
    assert.is_true(#lines(app) > 2)
    for _, col in ipairs({ 0, 1, 3, 6 }) do
      click(app, 2, col)
      assert.falsy(store.state.expanded.t1)
    end
    click(app, 1, 1)
    assert.is_true(store.state.expanded.t1)
  end)

  it("exposes only the three-cell control to Tab, Enter, and jump navigation", function()
    local app, store = open("completed")
    local list = targets.targets({ winid = app.winid })
    assert.equal(1, #list)
    assert.equal("button", list[1].role)
    assert.same({ 1, 1 }, list[1].pos)
    assert.same({ 1, 4 }, list[1].end_pos) -- exclusive end of the three ASCII cells
    move(app, 1, lines(app)[1]:find("list files", 1, true) - 1)
    press("<CR>")
    assert.falsy(store.state.expanded.t1)
    press("<Tab>")
    assert.same({ 1, 1 }, vim.api.nvim_win_get_cursor(app.winid))
    press("<CR>")
    assert.is_true(store.state.expanded.t1)
    press("<Space>")
    assert.falsy(store.state.expanded.t1)
  end)

  it("colors the group disclosure and count text in both fold states", function()
    local app, _, prefs = open("completed")
    prefs:set("collect_tool_calls", true)
    for _, control in ipairs({ "[+]", "[-]" }) do
      local header = control .. " 1 tool call completed"
      assert.equal(header, vim.trim(lines(app)[1]))
      assert.is_true(highlighted(app, "WeaveToolGroupSummary", 0, 3))
      assert.is_true(highlighted(app, "WeaveToolGroupSummary", 4, #header))
      click(app, 1, 1)
    end
    local hl = vim.api.nvim_get_hl(0, { name = "WeaveToolGroupSummary", link = false })
    assert.truthy(hl.fg)
    assert.truthy(hl.ctermfg)
  end)

  local function body_line(app, row)
    -- Treat non-breaking spaces like ordinary spaces in the displayed text.
    return (lines(app)[row] or ""):gsub("\194\160", " "):gsub(" +$", "")
  end

  it("separates each tool's outcomes in header order and merges them as calls finish", function()
    local app, store, prefs = open("completed")
    local read = { server = "clankbox", tool = "weave_read" }
    store:upsert_tool_call({ tool_call_id = "t2", mcp = read, status = "in_progress" })
    store:upsert_tool_call({ tool_call_id = "t3", mcp = { server = "git", tool = "read" }, status = "completed" })
    store:upsert_tool_call({ tool_call_id = "t4", mcp = read, status = "failed" })
    store:upsert_tool_call({ tool_call_id = "t5", mcp = read, status = "completed" })
    store:upsert_tool_call({ tool_call_id = "t6", mcp = read, status = "failed" })
    store:upsert_tool_call({ tool_call_id = "t7", mcp = read, status = "pending" })
    prefs:set("collect_tool_calls", true)
    assert.equal("[+] 3 tool calls completed, 2 failed, 2 in progress", vim.trim(lines(app)[1]))
    local body = "    execute · read · read ×2 · read ×2 · git:read"
    local function check_breakdown()
      assert.equal(body, body_line(app, 2))
      local line, start = lines(app)[2], 1
      for _, status in ipairs({ "completed", "failed", "in_progress" }) do
        local hl = Theme.HEADER_HL[status]
        local col = assert(line:find("read", start, true)) - 1
        assert.is_true(highlighted(app, hl, col, col + 4, 2), hl)
        start = col + 5
      end
    end
    check_breakdown()
    click(app, 1, 1)
    check_breakdown()
    store:upsert_tool_call({ tool_call_id = "t2", status = "completed" })
    assert.equal("    execute · read ×2 · read ×2 · read · git:read", body_line(app, 2))
    store:upsert_tool_call({ tool_call_id = "t7", status = "failed" })
    assert.equal("    execute · read ×2 · read ×3 · git:read", body_line(app, 2))
    click(app, 1, 1)
    assert.equal("[+] 4 tool calls completed, 3 failed", vim.trim(lines(app)[1]))
    assert.equal("    execute · read ×2 · read ×3 · git:read", body_line(app, 2))
    assert.equal(1, #targets.targets({ winid = app.winid }))
  end)

  it("keeps cancelled calls separate and merges pending calls on completion", function()
    local app, store, prefs = open("completed")
    store:upsert_tool_call({ tool_call_id = "t2", kind = "execute", status = "cancelled" })
    store:upsert_tool_call({ tool_call_id = "t3", kind = "execute", status = "pending" })
    prefs:set("collect_tool_calls", true)
    assert.equal("    execute · execute · execute", body_line(app, 2))
    local col = assert(lines(app)[2]:find("execute", 12, true)) - 1
    assert.is_true(highlighted(app, "@comment", col, col + 7, 2))
    store:upsert_tool_call({ tool_call_id = "t3", status = "completed" })
    assert.equal("    execute ×2 · execute", body_line(app, 2))
    store:upsert_tool_call({ tool_call_id = "t2", status = "completed" })
    local body = "    execute ×3"
    assert.equal("[+] 3 tool calls completed", vim.trim(lines(app)[1]))
    click(app, 1, 1)
    assert.equal("[-]", lines(app)[1]:sub(1, 3))
    assert.equal(body, body_line(app, 2))
    assert.truthy(table.concat(lines(app), "\n"):find("list files", 1, true))
    click(app, 1, 1)
    assert.equal(body, body_line(app, 2))
    assert.equal(1, #targets.targets({ winid = app.winid }))
  end)

  it("wraps between tools, keeps counts attached and makes continuation lines inert", function()
    local app, store, prefs = open("completed", nil, 26)
    for i = 2, 3 do
      store:upsert_tool_call({ tool_call_id = "t" .. i, status = "completed",
        mcp = { server = "github", tool = "find" } })
    end
    prefs:set("collect_tool_calls", true)
    assert.equal("    execute ·", body_line(app, 2))
    assert.equal("    github:find ×2", body_line(app, 3))
    click(app, 3, 6)
    press("<CR>")
    assert.equal("[+]", lines(app)[1]:sub(1, 3))
    local long = "server:look_up_the_latest_document_for_工具"
    store:upsert_tool_call({ tool_call_id = "long", status = "completed",
      mcp = { server = "server", tool = long:sub(8) } })
    local chunks = {}
    for row = 4, #lines(app) do
      local line = body_line(app, row)
      assert.equal("    ", line:sub(1, 4))
      assert.is_true(vim.api.nvim_strwidth(line) <= 26)
      chunks[#chunks + 1] = line:sub(5)
    end
    assert.equal(long, table.concat(chunks))
  end)

  it("limits a grouped summary's activation to its three-cell disclosure", function()
    local app, store, prefs = open("completed", "list files", 28)
    store:upsert_tool_call({ tool_call_id = "t2", status = "failed" })
    prefs:set("collect_tool_calls", true)
    local list = targets.targets({ winid = app.winid })
    assert.equal(1, #list)
    assert.same({ 1, 0 }, list[1].pos)
    assert.same({ 1, 3 }, list[1].end_pos)
    local wrapped = assert(lines(app)[2]:find("failed", 1, true)) - 1

    move(app, 1, 4)
    press("<CR>")
    assert.equal("[+]", lines(app)[1]:sub(1, 3))
    click(app, 2, wrapped)
    assert.equal("[+]", lines(app)[1]:sub(1, 3))
    click(app, 1, 1)
    assert.equal("[-]", lines(app)[1]:sub(1, 3))
    move(app, 2, wrapped)
    press("<CR>")
    assert.equal("[-]", lines(app)[1]:sub(1, 3))
    move(app, 1, 1)
    press("<CR>")
    assert.equal("[+]", lines(app)[1]:sub(1, 3))
  end)

  it("highlights only the disclosure glyph on hover", function()
    local app = open("completed")
    move(app, 1, 1)
    local ns = vim.api.nvim_get_namespaces().fibrous_inline_hover
    local marks = vim.api.nvim_buf_get_extmarks(app.bufnr, ns, 0, -1, { details = true })
    assert.equal(1, #marks)
    assert.equal(1, marks[1][3])
    assert.equal(4, marks[1][4].end_col)
    assert.equal(Theme.KIND_TAG_HL.completed, marks[1][4].hl_group)
    move(app, 1, lines(app)[1]:find("list files", 1, true) - 1)
    assert.equal(0, #vim.api.nvim_buf_get_extmarks(app.bufnr, ns, 0, -1, { details = true }))
  end)
end)
