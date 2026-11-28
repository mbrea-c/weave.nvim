-- Both the prompt and feedback editor grow with the number of lines of text.
-- Only the bordered feedback editor needs the two additional rows in height().

local M = {}

M.MIN_ROWS = 3
M.MAX_ROWS = 8

--- Number of editable rows for an input showing `text`.
--- @param text string|nil the input's current text
--- @param min_rows integer|nil taller floor (config may want a bigger resting
---   box); a floor above MAX_ROWS wins over the cap, below MIN_ROWS it is
---   ignored — the box never sinks under the minimum that keeps it readable
--- @return integer
function M.content_height(text, min_rows)
  local _, breaks = (text or ""):gsub("\n", "")
  local floor = math.max(min_rows or M.MIN_ROWS, M.MIN_ROWS)
  return math.min(math.max(breaks + 1, floor), math.max(M.MAX_ROWS, floor))
end

function M.height(text, min_rows)
  return M.content_height(text, min_rows) + 2
end

return M
