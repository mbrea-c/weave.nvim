-- Run in the checkout with the Fibrous typeset tools available.
vim.opt.rtp:prepend(vim.env.FIBROUS_PATH or "../fibrous.nvim")
vim.opt.rtp:prepend(".")
if vim.env.FIBROUS_TYPESET_TOOLS then
  vim.opt.rtp:prepend(vim.env.FIBROUS_TYPESET_TOOLS)
end
vim.o.termguicolors = true
local image = require("fibrous.image")
image.config.provider = "kitty"
image.config.cell_px = { w = 8, h = 16 }
local transfers = 0
image.config.writer = function(bytes)
  if bytes:find("a=T,U=1", 1, true) then
    transfers = transfers + 1
  end
end
local store = require("weave.session_store"):new()
local prefs = require("weave.settings").new_view()
prefs:set("follow", false)
store:append_entry({
  kind = "agent",
  text = "First **selected** sentence.\n\n" .. string.rep("A paragraph to scroll past.\n\n", 90),
})
local panel =
  require("weave.view.panel").open({ store = store, prefs = prefs, width = 66, content_visibility = "auto" })
local win, buf = panel.transcript.winid, panel.transcript.bufnr
local function lines()
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end
local function wait(f)
  assert(vim.wait(30000, f, 20), lines():sub(1, 500))
end
prefs:set("transcript_markdown", "Typeset")
wait(function()
  return transfers > 0 and lines():find(vim.fn.nr2char(0x10eeee), 1, true)
end)
assert(vim.api.nvim_buf_line_count(buf) > 80)
vim.api.nvim_set_current_win(win)
vim.api.nvim_win_set_cursor(win, { 62, 0 })
vim.fn.winrestview({ topline = 60, lnum = 62 })
local before = transfers
vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(win) })
wait(function()
  return transfers > before
end)
vim.api.nvim_feedkeys("K", "xt", false)
local peek = vim.api.nvim_get_current_buf()
assert(peek ~= buf and vim.api.nvim_buf_get_lines(peek, 0, 1, false)[1] == "First **selected** sentence.")
local comment = assert(
  require("weave.feedback").add({
    bufnr = peek,
    body = "Keep this phrase",
    range = { lnum = 1, end_lnum = 1, col = 9, end_col = 16 },
  })
)
assert(comment.target.spans[1].original == "selected")
assert(comment.target.spans[1].entry_id == store:transcript().records[1].id)
vim.api.nvim_feedkeys("q", "xt", false)
local top = vim.fn.getwininfo(win)[1].topline
prefs:set("transcript_markdown", "Source")
assert(vim.fn.getwininfo(win)[1].topline == top, "switching presentation moved the reader")
panel.visibility:reveal(1)
wait(function()
  return lines():find("First **selected**", 1, true)
end)
panel.close()
-- Sample the bitmap itself. Its last pixel is blank sheet past the short line.
local render = require("fibrous.typeset.render")
local start = render.start
local pixels = {}
render.start = function(opts, done, started)
  return start(opts, function(result, ...)
    if result then
      local sample = vim.system({ render.tool("python3"), "-c",
        "from PIL import Image; import sys; im=Image.open(sys.argv[1]); print(bytes(im.convert('RGB').getpixel((im.width-1, im.height-1))).hex())",
        result.pages[1] }, { text = true }):wait()
      assert(sample.code == 0, sample.stderr)
      pixels[opts.text] = vim.trim(sample.stdout)
    end
    done(result, ...)
  end, started)
end
local colors = require("weave.view.theme")
vim.api.nvim_set_hl(0, colors.USER_BUBBLE_HL, { bg = 0x334466 })
vim.api.nvim_set_hl(0, colors.PANEL_HL, { bg = 0x123456 })
local bubbles = require("weave.session_store"):new()
bubbles:append_entry({ kind = "user", text = "User sample." })
bubbles:append_entry({ kind = "agent", text = "Agent sample." })
prefs:set("transcript_markdown", "Typeset")
local second = require("weave.view.panel").open({ store = bubbles, prefs = prefs, width = 66 })
assert(vim.wait(30000, function()
  return pixels["User sample."] == "334466" and pixels["Agent sample."] == "123456"
end), vim.inspect(pixels))
vim.api.nvim_set_hl(0, colors.USER_BUBBLE_HL, { bg = 0x654321 })
vim.api.nvim_exec_autocmds("ColorScheme", {})
assert(vim.wait(30000, function() return pixels["User sample."] == "654321" end), vim.inspect(pixels))
second.close()
render.start = start
print("Weave typeset transcript, surface colors, scrolling and Raw Peek feedback passed")
