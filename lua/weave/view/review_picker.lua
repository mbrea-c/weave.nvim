local ui = require("fibrous.inline.components")
local Float = require("weave.view.float")
local action = require("weave.review.async").action
local Review = require("weave.review")
local Git = require("weave.review.git")
local M = {}
local page_size = 40

local function popup(title, rows)
  local app
  local function content()
    local children = { { comp = ui.label, props = { text = title, style = { text_hl = "Title" } } } }
    for _, item in ipairs(rows) do
      children[#children + 1] = { comp = ui.label, props = { text = item[1],
        role = item[2] and "button",
        on_press = item[2] and action(function() app.unmount(); item[2]() end) } }
    end
    return { comp = ui.col, children = children }
  end
  app = Float.mount(content, {})
  Float.chrome(app, { close = app.unmount, desc = "Close review picker" })
  return app
end

function M.sessions(v)
  local rows = {}
  for _, entry in ipairs(require("weave.registry").list()) do
    rows[#rows + 1] = { Review.session_name(entry), function()
      if entry.closing then return end
      local state = Review.for_session(entry)
      if not v.released and v.tab == vim.api.nvim_get_current_tabpage() then require("weave.view.review").open(state) end
    end }
  end
  if #rows == 0 then rows[1] = { "No open sessions" } end
  return popup("Review session", rows)
end

function M.commits(v, repo, skip, query)
  skip = skip or 0
  local function select(ref)
    local previous = v.state.refs[repo.name]
    v.state.refs[repo.name] = ref
    if not v.refresh() then v.state.refs[repo.name] = previous end
  end
  local rows = {
    { "Use selected session point", function() select(":checkpoint") end },
    { "Use upstream or parent branch", function() select(":default") end },
    { "Search by subject, branch, tag or SHA…", function()
      vim.ui.input({ prompt = "Commit search: ", default = query or "" }, function(value)
        if value and not v.released then M.commits(v, repo, 0, value) end
      end)
    end },
  }
  local commits, more = Git.commits(repo.dir, skip, query)
  for _, commit in ipairs(commits) do
    rows[#rows + 1] = { commit.label, function() select(commit.id) end }
  end
  if #commits == 0 then rows[#rows + 1] = { "No matching commits" } end
  if skip > 0 then rows[#rows + 1] = { "Newer commits", function() M.commits(v, repo, skip - page_size, query) end } end
  if more then rows[#rows + 1] = { "Older commits", function() M.commits(v, repo, skip + page_size, query) end } end
  return popup("Git base for " .. repo.name, rows)
end

return M
