-- Observe ordinary buffer edits for local review independently of the edit
-- delivery setting. Disk reloads and mutations inside a Weave write are
-- separate boundaries. Read buffer contents once per burst.
local Workspace = require("weave.review.workspace")
local Log = require("weave.revision_log")
local M = {}
local tracked, group = {}, nil

local function contents(buf)
  local n = vim.api.nvim_buf_line_count(buf)
  if vim.api.nvim_buf_get_offset(buf, n) > Workspace.file_limit then return nil end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return table.concat(lines, "\n") .. (vim.bo[buf].endofline and "\n" or "")
end

local function flush(buf, slot)
  if slot.dirty and vim.api.nvim_buf_is_loaded(buf) then
    local after = contents(buf)
    if slot.before and after and slot.before ~= after then
      slot.emit(slot.path, slot.before, after, "you")
    end
    slot.before, slot.dirty = after, false
  end
end
function M.flush()
  for buf, slot in pairs(tracked) do flush(buf, slot) end
end

function M.start(eligible, emit)
  local function track(buf)
    if tracked[buf] or not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then return end
    local path = vim.api.nvim_buf_get_name(buf)
    if path == "" or not eligible(path) then return end
    local slot = { path = path, before = contents(buf), emit = emit }
    tracked[buf] = slot
    vim.api.nvim_buf_attach(buf, false, {
      on_lines = function()
        if tracked[buf] ~= slot then return true end
        if Log.suppressed() then slot.before, slot.dirty = contents(buf), false
        else slot.dirty = true end
      end,
      on_reload = function()
        if tracked[buf] == slot then slot.before, slot.dirty = contents(buf), false end
      end,
      on_detach = function() if tracked[buf] == slot then tracked[buf] = nil end end,
    })
  end
  if not group then
    group = vim.api.nvim_create_augroup("WeaveReviewEdits", { clear = true })
    vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufWinEnter" }, {
      group = group, callback = function(ev) track(ev.buf) end,
    })
    vim.api.nvim_create_autocmd({ "InsertLeave", "BufWritePost", "BufUnload", "BufFilePre" }, {
      group = group, callback = function(ev)
        local slot = tracked[ev.buf]
        if slot then flush(ev.buf, slot) end
        if ev.event == "BufFilePre" then tracked[ev.buf] = nil end
      end,
    })
    vim.api.nvim_create_autocmd("BufFilePost", { group = group, callback = function(ev) track(ev.buf) end })
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do track(buf) end
end

function M.stop()
  if group then vim.api.nvim_del_augroup_by_id(group) end
  group, tracked = nil, {}
end

return M
