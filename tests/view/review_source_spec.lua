local Review = require("weave.review")
local View = require("weave.view.review")

describe("open working file from review", function()
  local root, origin, view
  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root .. "/nested", "p")
    vim.cmd.tabnew()
    origin = vim.api.nvim_get_current_tabpage()
  end)
  after_each(function()
    if view then view.close(); view = nil end
    if vim.api.nvim_tabpage_is_valid(origin) then
      vim.api.nvim_set_current_tabpage(origin)
      vim.cmd("tabclose!")
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.fs.relpath(root, vim.api.nvim_buf_get_name(buf)) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
    vim.fn.delete(root, "rf")
  end)

  local function open_at(win, needle)
    vim.api.nvim_set_current_win(win)
    assert.is_true(vim.fn.search("\\V" .. needle, "cw") > 0, needle)
    assert.truthy(vim.fn.maparg("o", "n") ~= "", "missing review edit mapping")
    vim.api.nvim_feedkeys("o", "xt", false)
  end

  it("jumps from headers, context, added and removed lines in the originating tab", function()
    local path = root .. "/nested/space #%.txt"
    vim.fn.writefile({ "one", "two", "old", "end", "old tail" }, path)
    local state = Review.new(root)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 2, -1, false, { "replacement", "extra", "end" })
    view = View.open(state)
    for _, jump in ipairs({ { "@@", 3 }, { "extra", 4 }, { "end", 5 }, { "-old tail", 5 }, { "-old", 3 } }) do
      open_at(view.detail.winid, jump[1])
      assert.equal(origin, vim.api.nvim_get_current_tabpage())
      assert.equal(buf, vim.api.nvim_get_current_buf())
      assert.equal(jump[2], vim.api.nvim_win_get_cursor(0)[1])
      assert.is_true(vim.bo[buf].modified)
      vim.api.nvim_set_current_tabpage(view.tab)
    end
  end)

  it("tracks a shifted line in a live buffer and keeps an unrelated dirty editor open", function()
    local editor = vim.api.nvim_get_current_win()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved draft" })
    local path = root .. "/nested/shift.txt"
    local state = Review.new(root)
    vim.fn.writefile({ "first", "edit here", "last" }, path)
    view = View.open(state)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "inserted after opening the review" })
    open_at(view.detail.winid, "edit here")
    assert.equal(buf, vim.api.nvim_get_current_buf())
    assert.equal(3, vim.api.nvim_win_get_cursor(0)[1])
    assert.equal("edit here", vim.api.nvim_get_current_line())
    assert.equal("unsaved draft", vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(editor), 0, 1, false)[1])
  end)

  it("opens the filename under the list cursor and leaves deleted files in review", function()
    local dir = root .. "/nested/line\nbreak"
    vim.fn.mkdir(dir, "p")
    local gone, added = root .. "/gone", dir .. "/added file"
    vim.fn.writefile({ "removed" }, gone)
    local state = Review.new(root)
    vim.fn.delete(gone)
    vim.fn.writefile({ "new" }, added)
    view = View.open(state)
    assert.equal("gone", view.path)
    open_at(view.list.winid, "added file")
    assert.equal(origin, vim.api.nvim_get_current_tabpage())
    assert.equal(added, vim.api.nvim_buf_get_name(0))
    open_at(view.list.winid, "D gone")
    assert.equal(view.tab, vim.api.nvim_get_current_tabpage())
    assert.equal(-1, vim.fn.bufnr(gone))
  end)
end)
