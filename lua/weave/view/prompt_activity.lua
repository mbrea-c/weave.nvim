-- The star and text shimmer share a clock while the agent is working.
local ui = require("fibrous.inline.components")
local Theme = require("weave.view.theme")

local labels = {
  idle = "Waiting", busy = "Busy", thinking = "Thinking",
  generating = "Generating", awaiting = "Needs approval",
}

-- Each frame occupies one cell. The eight-pointed stars increase in weight at the crest.
local star = { "⭑", "✴", "✸", "🟎", "🟏", "🟐", "🟏", "🟎", "✸", "✴" }

local function PromptActivity(ctx, props)
  local status = props.status
  local label = labels[status]
  local palette = Theme.PROMPT_ACTIVE[status]
  local active = palette ~= nil
  local frame = ctx.use_state(0)
  ctx.use_effect(function()
    if not active then return end
    local timer = vim.uv.new_timer()
    local started = vim.uv.now()
    timer:start(80, 80, vim.schedule_wrap(function()
      if not timer:is_closing() then
        frame.set(math.floor((vim.uv.now() - started) / 80))
      end
    end))
    return function()
      timer:stop()
      timer:close()
    end
  end, { active })

  local hl = props.focused and Theme.PROMPT_WAITING_FOCUSED_HL or Theme.PROMPT_WAITING_HL
  local glyph = "✧"
  local tick = frame.get()
  if palette then
    hl = palette.hl
    glyph = star[1 + math.floor(tick / 2) % #star]
  elseif status == "awaiting" then
    hl = Theme.PROMPT_APPROVAL_HL
    glyph = "!"
  end

  local text = { { glyph .. " ", hl = hl } }
  if palette then
    local center = (tick * 0.5) % (#label + 4) - 1
    for i = 1, #label do
      local strength = math.max(0, 1 - math.abs(i - center) / 2.5)
      local level = math.floor(strength * #palette.shimmer + 0.5)
      text[#text + 1] = { label:sub(i, i), hl = palette.shimmer[level] or hl }
    end
  else
    text[#text + 1] = { label, hl = hl }
  end
  if props.on_press then
    return { comp = ui.button, props = { theme = false, label = text, on_press = props.on_press, height = 1, width = #label + 2 } }
  end
  return { comp = ui.label, props = { text = text, height = 1, width = #label + 2 } }
end

return PromptActivity
