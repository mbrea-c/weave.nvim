local ui = require("fibrous.inline.components")
local Float = require("weave.view.float")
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
        on_press = item[2] and function() app.unmount(); item[2]() end } }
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
      if not entry.closing then require("weave.view.review").open(Review.for_session(entry)) end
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

function M.timeline(v, offset)
  offset = offset or 1
  if offset == 1 and not v.refresh() then return end
  local s = v.state
  local rows = {
    { "Checkpoint now", function() Review.checkpoint(s); v.refresh() end },
    { "Name selected point…", function()
      vim.ui.input({ prompt = "Checkpoint name: " }, function(name)
        if name and vim.trim(name) ~= "" and not v.released then Review.bookmark(s, name); v.refresh() end
      end)
    end },
  }
  for _, repo in ipairs(v.result.repos) do
    rows[#rows + 1] = { "Git base for " .. repo.name, function() M.commits(v, repo) end }
  end
  local points = Review.timeline(s)
  for i = offset, math.min(#points, offset + page_size - 1) do
    local p = points[i]
    local display = ("%s%s  %s"):format(s.selected == p and "* " or "", os.date("%H:%M:%S", p.time), p.label)
    rows[#rows + 1] = { display, function() Review.choose(s, p); v.refresh() end }
  end
  if offset > 1 then rows[#rows + 1] = { "Newer points", function() M.timeline(v, offset - page_size) end } end
  if offset + page_size <= #points then rows[#rows + 1] = { "Older points", function() M.timeline(v, offset + page_size) end } end
  return popup("Compare from", rows)
end

return M
