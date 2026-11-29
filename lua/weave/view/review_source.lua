local Workspace = require("weave.review.workspace")
local M = {}

-- A review stays frozen while other edits can move the corresponding source line.
local function live_line(file, buf, line)
  local current = Workspace.buffer(buf)
  if type(file.after) == "string" and type(current) == "string" and file.after ~= current then
    local offset = 0
    for _, hunk in ipairs(vim.text.diff(file.after, current, { result_type = "indices", ignore_cr_at_eol = true })) do
      local old, removed, new, added = unpack(hunk)
      if removed == 0 then old = old + 1 end
      if line < old then break end
      if line < old + removed then
        line = added == 0 and new + 1 or new + math.min(line - old, added - 1)
        offset = 0
        break
      end
      offset = offset + added - removed
    end
    line = line + offset
  end
  return math.max(1, math.min(line, vim.api.nvim_buf_line_count(buf)))
end

function M.open(view, file, line)
  if not file then return end
  local path = vim.fs.joinpath(view.state.root, file.path)
  local buf = require("weave.tools.editor_scope").find_buffer(path, true)
  if not (buf and vim.bo[buf].modified) and vim.fn.filereadable(path) ~= 1 then
    vim.notify("Weave: no working file at " .. path, vim.log.levels.WARN)
    return
  end
  local ok, err = pcall(function()
    buf = buf or vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    assert(vim.api.nvim_buf_is_loaded(buf), "Could not load " .. path)
    local win = vim.api.nvim_tabpage_is_valid(view.source_tab)
      and require("weave.feedback")._target_win(buf, view.source_tab)
    if win then
      vim.api.nvim_set_current_win(win)
      if vim.api.nvim_get_current_buf() ~= buf and (vim.bo.modified or vim.wo.winfixbuf) then vim.cmd.new() end
    else
      vim.cmd.tabnew()
      view.source_tab = vim.api.nvim_get_current_tabpage()
    end
    vim.bo[buf].buflisted = true
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_cursor(0, { live_line(file, buf, line), 0 })
    vim.cmd("normal! zv")
  end)
  if not ok then
    if vim.api.nvim_tabpage_is_valid(view.tab) then vim.api.nvim_set_current_tabpage(view.tab) end
    vim.notify("Weave: " .. tostring(err), vim.log.levels.WARN)
  end
end

return M
