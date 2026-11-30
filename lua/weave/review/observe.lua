-- Observe ordinary buffer edits for local review independently of the edit
-- delivery setting. Disk reloads and mutations inside a Weave write are
-- separate boundaries. Read buffer contents once per burst.
local Workspace = require("weave.review.workspace")
local Log = require("weave.revision_log")
local M = {}
local tracked, group, track_buffer = {}, nil, nil

local function contents(buf)
  return Workspace.buffer(buf)
end

local function untrack(buf)
  local slot = tracked[buf]
  if slot then slot.before, tracked[buf] = nil, nil end
end

local function flush(buf, slot)
  if slot.dirty and vim.api.nvim_buf_is_loaded(buf) then
    if not slot.eligible(slot.path) then untrack(buf); return end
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

function M.refresh(views)
  if not track_buffer then return end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do track_buffer(buf, views) end
end

function M.start(eligible, emit, remember)
  local function track(buf, views)
    if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then return end
    local path = vim.api.nvim_buf_get_name(buf)
    if path == "" or not eligible(path, views) then untrack(buf); return end
    if tracked[buf] then return end
    local slot = { path = path, before = contents(buf), emit = emit, eligible = eligible }
    if not vim.bo[buf].modified then remember(path, slot.before) end
    tracked[buf] = slot
    vim.api.nvim_buf_attach(buf, false, {
      on_lines = function()
        if tracked[buf] ~= slot then return true end
        if Log.suppressed() then
          if not eligible(path) then untrack(buf); return true end
          slot.before, slot.dirty = contents(buf), false
        else slot.dirty = true end
      end,
      on_reload = function()
        if tracked[buf] ~= slot then return end
        if eligible(path) then slot.before, slot.dirty = contents(buf), false else untrack(buf) end
      end,
      on_detach = function() if tracked[buf] == slot then untrack(buf) end end,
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
  track_buffer = track
  M.refresh({})
end

function M.stop()
  if group then vim.api.nvim_del_augroup_by_id(group) end
  for buf in pairs(tracked) do untrack(buf) end
  group, track_buffer = nil, nil
end

return M
