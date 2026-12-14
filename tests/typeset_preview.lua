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
-- A comment added through Raw Peek survives closing the peek. Check the rendered
-- image, its projected transcript location, and isolation between identical texts.
local render = require("fibrous.typeset.render")
local original = render.start
local renders, sheets_by_seed = {}, {}
render.start = function(opts, done, started)
  renders[opts.seed] = (renders[opts.seed] or 0) + 1
  return original(opts, function(result, ...)
    if result then
      sheets_by_seed[opts.seed] = table.concat(vim.fn.readfile(result.dir .. "/sheet-1.svg"), "\n")
    end
    done(result, ...)
  end, started)
end
local draft = require("weave.feedback_store")
draft.remove(comment.id)
vim.api.nvim_set_hl(0, "WeaveCodeFeedback", { fg = 0x102134, bg = 0xedbe79 })
local samples = require("weave.session_store"):new()
for _, kind in ipairs({ "user", "agent" }) do
  samples:append_entry({ kind = kind, text = "Two **identical phrases** and two identical phrases." })
end
local a, b = samples:transcript().records[1].id, samples:transcript().records[2].id
prefs:set("transcript_markdown", "Typeset")
local view = require("weave.view.panel").open({ store = samples, prefs = prefs, width = 66 })
vim.api.nvim_set_current_win(view.transcript.winid)
local function until_ready(f)
  assert(vim.wait(15000, f, 20), vim.inspect(renders))
end
until_ready(function() return sheets_by_seed[a] and sheets_by_seed[b] end)
local count = renders[b]
vim.api.nvim_win_set_cursor(view.transcript.winid, { 1, 0 })
vim.api.nvim_feedkeys("K", "xt", false)
local raw = vim.api.nvim_get_current_buf()
assert(raw ~= view.transcript.bufnr)
local pending = assert(require("weave.feedback").add({
  bufnr = raw, body = "This occurrence",
  range = { lnum = 1, end_lnum = 1, col = 35, end_col = 43 },
}))
assert(pending.target.spans[1].original == "identical")
vim.api.nvim_feedkeys("q", "xt", false)
until_ready(function() return sheets_by_seed[a]:find("#edbe79", 1, true) and draft.resolve(pending).state == "visible" end)
assert(sheets_by_seed[a]:find("#102134", 1, true))
local location = draft.resolve(pending)
assert(location.end_col >= location.col)
assert(draft.at_cursor(view.transcript.bufnr, location.lnum).id == pending.id)
assert(require("weave.feedback").goto_comment(pending.id))
assert(not sheets_by_seed[b]:find("#edbe79", 1, true) and renders[b] == count)
local handled = renders[a]
draft.update(pending.id, "Only editing the comment")
assert(renders[a] == handled)
draft.remove(pending.id)
until_ready(function() return not sheets_by_seed[a]:find("#edbe79", 1, true) end)
assert(renders[b] == count)
view.close()
render.start = original

-- Sample the bitmap itself. Its last pixel is blank sheet past the short line.
local render = require("fibrous.typeset.render")
assert(vim.fn.executable(render.tool("inkgrain")) == 1, "Inkgrain is missing")
local start = render.start
local pixels, sheets = {}, {}
render.start = function(opts, done, started)
  return start(opts, function(result, ...)
    if result then
      local sample = vim.system({ "python3", "-c",
        "from PIL import Image; import sys; im=Image.open(sys.argv[1]); print(bytes(im.convert('RGB').getpixel((im.width-1, im.height-1))).hex())",
        result.pages[1] }, { text = true }):wait()
      assert(sample.code == 0, sample.stderr)
      pixels[opts.text] = vim.trim(sample.stdout)
      sheets[opts.text] = table.concat(vim.fn.readfile(result.dir .. "/sheet-1.svg"), "\n")
    end
    done(result, ...)
  end, started)
end
local colors = require("weave.view.theme")
vim.api.nvim_set_hl(0, colors.USER_BUBBLE_HL, { bg = 0x334466 })
vim.api.nvim_set_hl(0, colors.PANEL_HL, { bg = 0x123456 })
vim.api.nvim_set_hl(0, colors.USER_MARKER_HL, { fg = 0xbc6543 })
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
assert(sheets["User sample."]:find("#bc6543", 1, true), "prompt marker missing from first typeset line")
assert(not sheets["Agent sample."]:find("#bc6543", 1, true))
local form = require("weave.view.settings_window").open({view = prefs})
local function press(label)
  assert(vim.fn.search(label, "w") > 0, label)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
end
vim.api.nvim_set_current_win(form.winid)
press("Typeset appearance")
local appearance = vim.api.nvim_get_current_win()
assert(appearance ~= form.winid)
local fields = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
for _, field in ipairs({"Body font", "Heading font", "Code font", "Size (pt)", "Number headings"}) do
  assert(fields:find(field, 1, true), field)
end
press("Number headings")
press("Apply")
assert(not vim.api.nvim_win_is_valid(appearance) and prefs.state.typeset_style.heading_numbering)
local isolated = require("weave.settings").new_view()
prefs:set("typeset_style", { colors = "Editor", font_size = 19, body_font = "serif" })
local prior = sheets["User sample."]
assert(vim.wait(30000, function() return sheets["User sample."] ~= prior end), "font change did not repaint prompt")
assert(isolated.state.typeset_style.font_size == nil, "style escaped this panel")
local off = { on = false }
prefs:set("typeset_style", { colors = "Paper", paper_effects = {
  grain = off, bleed = off, crease = off, coffee = off,
} })
assert(vim.wait(30000, function()
  return pixels["User sample."] == "f2ebdc" and pixels["Agent sample."] == "f2ebdc"
end), vim.inspect(pixels))
second.close()
render.start = start
print("Weave typeset transcript, surface colors, scrolling and Raw Peek feedback passed")
