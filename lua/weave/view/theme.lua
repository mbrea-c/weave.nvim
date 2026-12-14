-- Highlight groups + glyph tables for the fibrous view. Pure data + one-time
-- highlight-group setup (no view state). Ported from agentic's
-- reactive/view/theme.lua. Defining the groups at module load is intentional:
-- it runs once when the view is first required, and every group uses
-- `default = true` so a user's explicit :highlight always wins.

local M = {}

M.PANEL_HL = "WeavePanelSurface"
M.PROMPT_HEADER_HL = "WeavePromptHeaderSurface"
M.PROMPT_HL = "WeavePromptSurface"
M.PROMPT_FOCUSED_HL = "WeavePromptFocusedSurface"
M.PROMPT_WAITING_HL = "WeavePromptWaiting"
M.PROMPT_WAITING_FOCUSED_HL = "WeavePromptWaitingFocused"
-- Keep the existing activity and shimmer highlight names for Generating.
M.PROMPT_ACTIVE = {
  busy = { hl = "WeavePromptBusy", dark = 0xc1a0e9, light = 0x78449b, cterm = { 183, 97 } },
  thinking = { hl = "WeavePromptThinking", dark = 0xdfd86e, light = 0x756900, cterm = { 186, 100 } },
  generating = { hl = "WeavePromptActivity", dark = 0xf57777, light = 0xb53238, cterm = { 210, 124 } },
}
for status, palette in pairs(M.PROMPT_ACTIVE) do
  palette.shimmer = {}
  local prefix = status == "generating" and "WeavePrompt" or palette.hl
  for i = 1, 5 do palette.shimmer[i] = prefix .. "Shimmer" .. i end
end
M.PROMPT_APPROVAL_HL = "WeavePromptApproval"
M.PROMPT_TITLE_HL = "WeavePromptTitle"
M.DIVIDER_HL = "WeavePanelDivider"

--- Set the window's surface while preserving unrelated window highlights.
--- @param win integer
--- @param group string
function M.apply_surface(win, group)
  local remap = { Normal = true, NormalNC = true, NormalFloat = true }
  local pairs = {}
  for pair in vim.wo[win].winhighlight:gmatch("[^,]+") do
    if not remap[pair:match("^([^:]+):")] then
      pairs[#pairs + 1] = pair
    end
  end
  for _, name in ipairs({ "Normal", "NormalNC", "NormalFloat" }) do
    pairs[#pairs + 1] = name .. ":" .. group
  end
  -- Set the local value only. Neovim copies window defaults into new popups.
  vim.wo[win][0].winhighlight = table.concat(pairs, ",")
end

--- Glyphs for tool-call status. `awaiting_permission` is not an ACP status —
--- it's derived in the view when a pending permission request targets the
--- tool call. ACP has no "cancelled" status; the protocol enum is pending /
--- in_progress / completed / failed.
M.STATUS_ICON = {
  pending = "○",
  in_progress = "◐",
  completed = "●",
  failed = "✗",
  awaiting_permission = "",
}

-- One glyph per ACP ToolKind so a tool-call header is self-describing even
-- when the agent sends no title. Unknown kinds fall back to "other".
M.KIND_ICON = {
  read = " ",
  edit = " ",
  delete = " ",
  move = " ",
  search = " ",
  execute = " ",
  think = " ",
  fetch = " ",
  other = " ",
}

-- Collapsed/expanded affordance drawn at the head of every tool-call row.
M.CHEVRON = { collapsed = "[+]", expanded = "[-]" }
M.TOOL_GROUP_SUMMARY_HL = "WeaveToolGroupSummary"
M.TOOL_GROUP_NAME_HL = "WeaveToolGroupName"

-- Default foreground per tool-call status. These seed the standalone
-- WeaveToolHeader*/WeaveToolKindTag* groups below; they are NOT derived
-- from Diagnostic* (a theme's DiagnosticInfo is often ~Normal fg). Users are
-- expected to set these groups explicitly — the defaults are just sensible
-- initial colours.
local STATUS_DEFAULT_FG = {
  pending = "#7aa2f7", -- blue
  in_progress = "#e0af68", -- amber
  completed = "#9ece6a", -- green
  failed = "#f7768e", -- red
  awaiting_permission = "#bb9af7", -- purple
}

--- status -> header highlight group name (plain, status colour).
--- @type table<string, string>
M.HEADER_HL = {}
--- status -> kind-tag highlight group name (bold, same status colour).
--- @type table<string, string>
M.KIND_TAG_HL = {}

local function status_suffix(status)
  return status
    :gsub("_(%l)", function(c)
      return c:upper()
    end)
    :gsub("^%l", string.upper)
end

-- Define the user-facing groups ONCE with { default = true }, so an explicit
-- user :highlight/nvim_set_hl always wins and is never clobbered.
for status, fg in pairs(STATUS_DEFAULT_FG) do
  local suffix = status_suffix(status)
  M.HEADER_HL[status] = "WeaveToolHeader" .. suffix
  M.KIND_TAG_HL[status] = "WeaveToolKindTag" .. suffix
  vim.api.nvim_set_hl(0, M.HEADER_HL[status], { fg = fg, default = true })
  vim.api.nvim_set_hl(0, M.KIND_TAG_HL[status], { fg = fg, bold = true, default = true })
end

-- Context-usage bar (sidebar Usage section): a horizontal fill drawn with block
-- octants (a 2x4 sub-canvas per cell). Full cells are █; the boundary cell fills
-- an octant column-major — left column bottom-up to a half-lit ▌, then the right
-- to full — so a W-cell bar resolves 8W steps, one glyph doing a whole cell's
-- worth of precision. The lit glyphs are FOREGROUND-coloured by fullness (green
-- with headroom, amber past two thirds, red near the cap — the tool-status
-- palette); every cell, lit or not, carries the SAME background tint so a
-- partially-lit octant's unlit sub-cells read as the track, not a hole. The bg
-- is therefore baked into the fill groups too, not just the track group (a text
-- span replaces the cell highlight, so a node background wouldn't show under it).
-- default = true keeps a user override authoritative.
local USAGE_TRACK_BG = "#3b4261" -- subtle slate under the whole bar row
M.USAGE_BAR_HL = {
  low = "WeaveUsageBarLow",
  mid = "WeaveUsageBarMid",
  high = "WeaveUsageBarHigh",
}
M.USAGE_TRACK_HL = "WeaveUsageBarTrack"
vim.api.nvim_set_hl(0, M.USAGE_BAR_HL.low, { fg = STATUS_DEFAULT_FG.completed, bg = USAGE_TRACK_BG, default = true })
vim.api.nvim_set_hl(0, M.USAGE_BAR_HL.mid, { fg = STATUS_DEFAULT_FG.in_progress, bg = USAGE_TRACK_BG, default = true })
vim.api.nvim_set_hl(0, M.USAGE_BAR_HL.high, { fg = STATUS_DEFAULT_FG.failed, bg = USAGE_TRACK_BG, default = true })
vim.api.nvim_set_hl(0, M.USAGE_TRACK_HL, { bg = USAGE_TRACK_BG, default = true })

-- Thinking tag: link to @comment as a default so it tracks the theme's
-- comment colour out of the box, while a user override still wins.
M.THINKING_TAG_HL = "WeaveThinkingTag"
vim.api.nvim_set_hl(0, M.THINKING_TAG_HL, { link = "@comment", default = true })

-- User text stays neutral. The leading marker identifies the speaker.
M.USER_MSG_HL = "WeaveUserMessage"
M.USER_MARKER_HL = "WeaveUserMarker"

-- Raise user messages by blending the panel background toward its foreground.
-- Match the border to the fill, with a separate highlight for the marker.
-- ColorScheme reapplies defaults and preserves colorscheme overrides.
M.USER_BUBBLE_HL = "WeaveUserBubble"
M.USER_BUBBLE_BORDER_HL = "WeaveUserBubbleBorder"

-- A resolved lookup can pick up the current window's winhighlight remaps.
-- Follow the global links when deriving shared colors from inside the panel.
local function global_highlight(name)
  local seen = {}
  while not seen[name] do
    seen[name] = true
    local hl = vim.api.nvim_get_hl(0, { name = name })
    if not hl.link then return hl end
    name = hl.link
  end
  return {}
end

local function blend(bg, fg, amount)
  local mixed = 0
  for _, shift in ipairs({ 16, 8, 0 }) do
    local b = bit.band(bit.rshift(bg, shift), 0xff)
    local f = bit.band(bit.rshift(fg, shift), 0xff)
    mixed = bit.bor(mixed, bit.lshift(math.floor(b + (f - b) * amount + 0.5), shift))
  end
  return mixed
end

local function define_panel_highlights()
  vim.api.nvim_set_hl(0, M.PANEL_HL, { link = "NormalFloat", default = true })
  vim.api.nvim_set_hl(0, M.PROMPT_HL, { link = "Pmenu", default = true })
  vim.api.nvim_set_hl(0, M.DIVIDER_HL, { link = "FibrousBorder", default = true })
  vim.api.nvim_set_hl(0, M.USER_MARKER_HL, { link = "FibrousTitle", default = true })
  local normal = global_highlight("Normal")
  local panel = global_highlight(M.PANEL_HL)
  normal.bg, normal.fg = panel.bg or normal.bg, panel.fg or normal.fg
  vim.api.nvim_set_hl(0, M.USER_MSG_HL, { fg = normal.fg, default = true })
  vim.api.nvim_set_hl(0, M.PROMPT_TITLE_HL, { fg = normal.fg, default = true })
  if normal.bg and normal.fg then
    vim.api.nvim_set_hl(0, M.USER_BUBBLE_HL, { bg = blend(normal.bg, normal.fg, 0.1), default = true })
  end
  local prompt = global_highlight(M.PROMPT_HL)
  local bg = prompt.bg or normal.bg or (vim.o.background == "dark" and 0x202020 or 0xeeeeee)
  local fg = prompt.fg or normal.fg or (vim.o.background == "dark" and 0xffffff or 0x101010)
  vim.api.nvim_set_hl(0, M.PROMPT_FOCUSED_HL, { bg = blend(bg, fg, 0.10), fg = fg, default = true })
  local dark = vim.o.background == "dark"
  vim.api.nvim_set_hl(0, M.TOOL_GROUP_SUMMARY_HL, {
    fg = dark and 0x7aa2f7 or 0x315fa6, ctermfg = dark and 111 or 25, default = true,
  })
  local panel_bg = normal.bg or (dark and 0x181818 or 0xf6f6f6)
  local summary = global_highlight(M.TOOL_GROUP_SUMMARY_HL)
  vim.api.nvim_set_hl(0, M.TOOL_GROUP_NAME_HL, {
    fg = blend(panel_bg, summary.fg or fg, 0.80), ctermfg = dark and 74 or 60, default = true,
  })
  local focused = global_highlight(M.PROMPT_FOCUSED_HL)
  local header_bg = blend(panel_bg, bg, 0.5)
  if header_bg == panel_bg or header_bg == bg or header_bg == focused.bg then
    -- Some schemes use the same fill for the transcript and draft.
    header_bg = blend(panel_bg, fg, 0.06)
  end
  local header_cterm
  for _, shade in ipairs(dark and { 236, 235, 237, 238 } or { 253, 254, 252, 251 }) do
    if shade ~= (panel.ctermbg or normal.ctermbg) and shade ~= prompt.ctermbg and shade ~= focused.ctermbg then
      header_cterm = shade
      break
    end
  end
  vim.api.nvim_set_hl(0, M.PROMPT_HEADER_HL, { bg = header_bg, ctermbg = header_cterm, default = true })
  vim.api.nvim_set_hl(0, M.PROMPT_WAITING_HL, {
    fg = dark and 0x7295c6 or 0x586f95, ctermfg = 67, default = true,
  })
  vim.api.nvim_set_hl(0, M.PROMPT_WAITING_FOCUSED_HL, {
    fg = dark and 0x83adf5 or 0x315fa6, ctermfg = dark and 111 or 25, default = true,
  })
  vim.api.nvim_set_hl(0, M.PROMPT_APPROVAL_HL, {
    fg = dark and 0xe8b76c or 0x955a13, ctermfg = dark and 215 or 130, default = true,
  })
  for _, palette in pairs(M.PROMPT_ACTIVE) do
    local base = dark and palette.dark or palette.light
    vim.api.nvim_set_hl(0, palette.hl, {
      fg = base, ctermfg = palette.cterm[dark and 1 or 2], default = true,
    })
    local activity = global_highlight(palette.hl)
    for i, group in ipairs(palette.shimmer) do
      vim.api.nvim_set_hl(0, group, {
        -- Vary brightness within the status hue, even on a tinted panel.
        fg = blend(activity.fg or base, dark and 0xffffff or 0x000000, 0.48 * i / #palette.shimmer),
        bold = i >= 4,
        ctermfg = activity.ctermfg or palette.cterm[dark and 1 or 2], cterm = { bold = i >= 4 }, default = true,
      })
    end
  end
  local bubble = global_highlight(M.USER_BUBBLE_HL)
  if bubble.bg or bubble.ctermbg then
    vim.api.nvim_set_hl(0, M.USER_BUBBLE_BORDER_HL, {
      fg = bubble.bg, bg = bubble.bg,
      ctermfg = bubble.ctermbg, ctermbg = bubble.ctermbg, default = true,
    })
  end
end
define_panel_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("WeavePanelHighlights", { clear = true }),
  callback = define_panel_highlights,
})

--- Plan-task glyphs, one per status. The sidebar's task list uses these (NOT
--- STATUS_ICON, which is the tool-call vocabulary): pending stays a plain
--- outline, in-progress fills it, done/failed are check/cross. ACP's plan
--- enum has no "failed", but the tool-call enum does — mapped defensively in
--- case an agent sends it.
M.TASK_ICON = {
  pending = "□",
  in_progress = "■",
  completed = "✔",
  failed = "✖",
}

--- status -> icon highlight group (the TEXT dims separately via TASK_DONE_HL;
--- the icon keeps its colour and is never struck through). No pending entry:
--- a not-started task renders entirely plain.
--- @type table<string, string>
M.TASK_ICON_HL = {
  in_progress = "WeaveTaskIconInProgress",
  completed = "WeaveTaskIconDone",
  failed = "WeaveTaskIconFailed",
}
vim.api.nvim_set_hl(0, M.TASK_ICON_HL.in_progress, { fg = STATUS_DEFAULT_FG.in_progress, default = true })
vim.api.nvim_set_hl(0, M.TASK_ICON_HL.completed, { fg = STATUS_DEFAULT_FG.completed, default = true })
vim.api.nvim_set_hl(0, M.TASK_ICON_HL.failed, { fg = STATUS_DEFAULT_FG.failed, default = true })

-- Done/failed plan-task TEXT: strikethrough + comment-dim. `link` can't ADD
-- strikethrough to a linked group's attrs, so derive the dim colour from
-- @comment's fg and set it explicitly; re-derived on ColorScheme so it tracks
-- the active theme. default = true keeps a user override authoritative.
M.TASK_DONE_HL = "WeaveTaskDone"
local function define_task_done_hl()
  local comment = vim.api.nvim_get_hl(0, { name = "@comment", link = false })
  local fg = comment.fg or vim.api.nvim_get_hl(0, { name = "Comment", link = false }).fg
  vim.api.nvim_set_hl(0, M.TASK_DONE_HL, { fg = fg, strikethrough = true, default = true })
end
define_task_done_hl()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("WeaveTaskDoneHl", { clear = true }),
  callback = define_task_done_hl,
})

-- Permission options that PERSIST: answering one writes a rule into weave's
-- client-side permission store, so it changes how every future call resolves
-- rather than just this one. Amber, the same "this is not the default path"
-- signal used for the Auto permission preset.
M.PERMISSION_PERSIST_HL = "WeavePermissionPersist"
vim.api.nvim_set_hl(0, M.PERMISSION_PERSIST_HL, { fg = "#e0af68", bold = true, default = true })

-- Permission preset labels keep their existing highlight names for colorschemes.
M.PROMPT_PRESET_HL = {
  ask = "WeavePromptBorderAsk",
  read_only = "WeavePromptBorderReadOnly",
  edit = "WeavePromptBorderEdit",
  auto = "WeavePromptBorderAuto",
  unsandboxed_ask = "WeavePromptBorderAsk",
  unsandboxed_read_only = "WeavePromptBorderReadOnly",
  unsandboxed_edit = "WeavePromptBorderEdit",
  unsandboxed_auto = "WeavePromptBorderUnsandboxedAuto",
}

vim.api.nvim_set_hl(0, M.PROMPT_PRESET_HL.ask, { link = M.PROMPT_TITLE_HL, default = true })
vim.api.nvim_set_hl(0, M.PROMPT_PRESET_HL.read_only, { fg = "#7dcfff", default = true })
vim.api.nvim_set_hl(0, M.PROMPT_PRESET_HL.edit, { fg = "#bb9af7", default = true })
vim.api.nvim_set_hl(0, M.PROMPT_PRESET_HL.auto, { fg = "#e0af68", default = true })
vim.api.nvim_set_hl(0, M.PROMPT_PRESET_HL.unsandboxed_auto, { fg = "#f7768e", default = true })

-- Inline code feedback: the span a user has attached a comment to, highlighted
-- in the CODE buffer itself (not in weave's own windows), so it has to be
-- legible over an arbitrary colourscheme's syntax highlighting. Both fg and bg
-- are therefore set explicitly rather than tinting the bg alone and hoping the
-- theme's foregrounds stay readable on yellow. default = true, so a user who
-- finds a solid amber block too loud over their code can link this anywhere.
M.CODE_FEEDBACK_HL = "WeaveCodeFeedback"
vim.api.nvim_set_hl(0, M.CODE_FEEDBACK_HL, { fg = "#1a1b26", bg = "#e0af68", default = true })

--- Agent-side annotations (weave.annotations): the OTHER direction of the same
--- idea, so a distinct group. Teal rather than amber, because a user comment
--- awaiting send and a note the agent left are different things to see in the
--- same file.
M.ANNOTATION_HL = "WeaveAnnotation"
vim.api.nvim_set_hl(0, M.ANNOTATION_HL, { fg = "#1a1b26", bg = "#7dcfff", default = true })

--- The annotation's message, rendered as virtual lines beside the code.
M.ANNOTATION_TEXT_HL = "WeaveAnnotationText"
vim.api.nvim_set_hl(0, M.ANNOTATION_TEXT_HL, { fg = "#7dcfff", italic = true, default = true })

--- Tutor-mode transcript entries: weave talking to the agent on the user's
--- behalf (edit batches, mode announcements). Deliberately quiet — these are
--- bookkeeping the user can peek at, not messages they wrote.
M.TUTOR_MSG_HL = "WeaveTutorMessage"
vim.api.nvim_set_hl(0, M.TUTOR_MSG_HL, { link = "@comment", default = true })

return M
