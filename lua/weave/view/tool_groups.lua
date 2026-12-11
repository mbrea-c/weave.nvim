-- Each display row is a canonical entry sequence or a group header. A closed
-- group occupies one item. An open group's calls virtualize independently.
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
        group = { first = sequence, ids = {}, header = #projection.rows + 1 }
        projection.tail = group
        projection.rows[group.header] = group
      end
      group.ids[#group.ids + 1] = entry.tool_call_id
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

local function status_counts(group, calls)
  local completed, failed, cancelled = 0, 0, 0
  for _, id in ipairs(group.ids) do
    local status = calls[id].status
    if status == "completed" then completed = completed + 1
    elseif status == "failed" then failed = failed + 1
    elseif status == "cancelled" then cancelled = cancelled + 1 end
  end
  local counts = {}
  local function bucket(count, description)
    if count == 0 then return end
    local noun = #counts == 0 and (count == 1 and " tool call" or " tool calls") or ""
    counts[#counts + 1] = count .. noun .. " " .. description
  end
  bucket(completed, "completed")
  bucket(failed, "failed")
  bucket(cancelled, "cancelled")
  bucket(#group.ids - completed - failed - cancelled, "in progress")
  return table.concat(counts, ", ")
end

function M.label(group, projection, expanded)
  -- A streamed token or scroll does not change the counts of a long run.
  if group.version ~= projection.version then
    group.counts = status_counts(group, projection.calls)
    group.version = projection.version
  end
  return (expanded and "[-] " or "[+] ") .. group.counts
end

return M
