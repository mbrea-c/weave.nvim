-- Each display item is a canonical entry sequence or a group with a header
-- and a persistent breakdown. An open group's calls virtualize independently.
local Theme = require("weave.view.theme")
local ToolCall = require("weave.view.tool_call")
local M = {}

local function awaiting(state, id)
  if state.awaiting_tool_calls[id] then return true end
  if not state.awaiting_inputs then return false end
  local call = state.tool_calls[id]
  if call.status == "completed" or call.status == "failed" or call.status == "cancelled" then return false end
  for _, input in ipairs(state.awaiting_inputs) do
    -- If either side omitted the arguments there is no reliable way to
    -- distinguish concurrent calls. Leave the possible matches visible.
    if input == true or not call.input or vim.deep_equal(call.input, input) then return true end
  end
  return false
end

local function project(view, state, show_thoughts)
  local projection = view.projection
  if not projection or projection.thoughts ~= show_thoughts or projection.awaiting ~= state.awaiting_tool_calls
    or (state.awaiting_inputs and projection.calls ~= state.tool_calls) then
    projection = { thoughts = show_thoughts, awaiting = state.awaiting_tool_calls, count = 0,
      rows = {}, index_of = {}, group_of = {} }
    view.projection = projection
  end
  if projection.calls ~= state.tool_calls then
    projection.calls = state.tool_calls
    projection.version = (projection.version or 0) + 1
  end
  -- Entries only append. Streaming text keeps its sequence, and status
  -- updates only affect membership while a client-side approval is pending.
  for sequence = projection.count + 1, #state.entries do
    local entry = state.entries[sequence]
    if entry.kind == "tool_call" and state.tool_calls[entry.tool_call_id] and not awaiting(state, entry.tool_call_id) then
      local group = projection.tail
      if not group then
        group = { first = sequence, members = {}, header = #projection.rows + 1 }
        projection.tail = group
        projection.rows[group.header] = group
      end
      group.members[#group.members + 1] = { id = entry.tool_call_id }
      projection.group_of[sequence] = group
      if view.open[group.first] then projection.rows[#projection.rows + 1] = sequence end
    elseif entry.kind ~= "thought" or show_thoughts then
      projection.tail = nil
      projection.rows[#projection.rows + 1] = sequence
    end
    projection.index_of[sequence] = #projection.rows
  end
  projection.count = #state.entries
  return projection
end

function M.use(ctx, state, history, prefs)
  local view = ctx.use_ref()
  local tick = ctx.use_state(0)
  tick.get()
  if view.history ~= history then
    view.history, view.open, view.projection = history, {}, nil
  end
  local fold = state.fold_all_request
  if not prefs.collect_tool_calls then
    view.fold = fold
    view.projection, view.request = nil, state.reveal_request
    return
  end
  local projection = project(view, state, prefs.show_thoughts)
  if fold and fold ~= view.fold then
    view.open = {}
    if fold.expanded then
      for _, group in ipairs(projection.rows) do
        if type(group) == "table" then view.open[group.first] = true end
      end
    end
    view.projection = nil
    projection = project(view, state, prefs.show_thoughts)
  end
  view.fold = fold
  local request = state.reveal_request
  if request and request ~= view.request then
    local group = projection.group_of[request.sequence]
    if group and not view.open[group.first] then
      view.open[group.first], view.projection = true, nil
      projection = project(view, state, prefs.show_thoughts)
    end
  end
  view.request = request
  local function toggle(group)
    view.open[group.first] = not view.open[group.first] or nil
    view.projection = nil
    tick.set(tick.get() + 1)
  end
  return projection, view.open, toggle
end

-- The header and each tool use the same buckets in the same order.
local outcomes = {
  { status = "completed", hl = Theme.HEADER_HL.completed },
  { status = "failed", hl = Theme.HEADER_HL.failed },
  { status = "cancelled", hl = "@comment" },
  { status = "in_progress", hl = Theme.HEADER_HL.in_progress },
}

-- Fibrous wraps on whitespace and hard-breaks overlong words. Bind the
-- count and separator to the name, leaving a break before the next tool.
local nbsp = "\194\160"
local function breakdown(tools)
  local spans = {}
  for _, tool in ipairs(tools) do
    for _, outcome in ipairs(outcomes) do
      local count = tool[outcome.status]
      if count then
        if #spans > 0 then spans[#spans + 1] = { nbsp .. "· ", hl = "@comment" } end
        local label = count == 1 and tool.name or tool.name .. nbsp .. "×" .. count
        spans[#spans + 1] = { label, hl = outcome.hl }
      end
    end
  end
  return spans
end

local function summarize(members)
  local totals, tools, by_name = {}, {}, {}
  for _, outcome in ipairs(outcomes) do totals[outcome.status] = 0 end
  for _, member in ipairs(members) do
    local name, status = member.name, member.call.status
    -- Pending calls count as in progress unless held out for permission.
    if not totals[status] then status = "in_progress" end
    totals[status] = totals[status] + 1
    local tool = by_name[name]
    if not tool then
      tool = { name = name }
      tools[#tools + 1] = tool
      by_name[name] = tool
    end
    tool[status] = (tool[status] or 0) + 1
  end
  local counts = {}
  for _, outcome in ipairs(outcomes) do
    local count = totals[outcome.status]
    if count > 0 then
      local noun = #counts == 0 and (count == 1 and " tool call" or " tool calls") or ""
      counts[#counts + 1] = count .. noun .. " " .. outcome.status:gsub("_", " ")
    end
  end
  return { counts = table.concat(counts, ", "), breakdown = breakdown(tools) }
end

function M.summary(group, projection)
  if group.version == projection.version then return group.summary end
  -- The store replaces only the changed call. Reuse the other names (which
  -- may require argument matching) and keep unrelated group props stable.
  for _, member in ipairs(group.members) do
    local call = projection.calls[member.id]
    if call ~= member.call then
      local name = ToolCall.tool_tag(call, true)
      if not member.call or name ~= member.name or call.status ~= member.call.status then
        group.summary = nil
      end
      member.call, member.name = call, name
    end
  end
  group.version = projection.version
  group.summary = group.summary or summarize(group.members)
  return group.summary
end

return M
