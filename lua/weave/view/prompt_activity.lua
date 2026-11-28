-- A soft highlight travels across the active status word. Idle and approval
-- use a single static highlight and allocate no timer.
local ui = require("fibrous.inline.components")
local Theme = require("weave.view.theme")

local labels = {
  idle = "Waiting", busy = "Busy", thinking = "Thinking",
  generating = "Generating", awaiting = "Needs approval",
}

local function PromptActivity(ctx, props)
  local status = props.status
  local label = labels[status]
  local active = status == "thinking" or status == "generating" or status == "busy"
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

  local text = label
  local hl = props.focused and Theme.PROMPT_WAITING_FOCUSED_HL or Theme.PROMPT_WAITING_HL
  if active then
    hl = Theme.PROMPT_ACTIVITY_HL
    local center = (frame.get() * 0.5) % (#label + 4) - 1
    text = {}
    for i = 1, #label do
      local distance = math.abs(i - center)
      local strength = math.max(0, 1 - distance / 2.5)
      local level = math.floor(strength * #Theme.PROMPT_SHIMMER + 0.5)
      text[i] = { label:sub(i, i), hl = Theme.PROMPT_SHIMMER[level] or hl }
    end
  elseif status == "awaiting" then
    hl = Theme.PROMPT_APPROVAL_HL
  end
  return { comp = ui.label, props = { text = text, height = 1, width = #label, style = { text_hl = hl } } }
end

return PromptActivity
