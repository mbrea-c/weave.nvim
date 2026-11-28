local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end

describe("workspace diff review", function()
  local root
  before_each(function()
    root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
  end)
  after_each(function() vim.fn.delete(root, "rf") end)

  it("reviews net edits, unsaved text, creations and deletions outside Git", function()
    local Review = require("weave.review")
    write(root .. "/file", { "one", "two", "three" })
    write(root .. "/gone", { "gone" })
    local state = Review.new(root)
    local buf = vim.fn.bufadd(root .. "/file")
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "new" })
    write(root .. "/empty", {})
    vim.fn.delete(root .. "/gone")
    local result = Review.refresh(state)
    assert.same({ "empty", "file", "gone" }, result.paths)
    assert.equal("one\nnew\nthree\n", result.files.file.after)
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "two" })
    assert.is_nil(Review.refresh(state).files.file)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("attributes a live unsaved edit without enabling edit delivery", function()
    local Review = require("weave.review")
    local path = root .. "/tracked.lua"
    write(path, { "before" })
    local entry = { session = { get_store = function(self) return self end,
      permissions = function() return { project_root = function() return root end } end } }
    Review.watch(entry)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine" })
    local s = Review.for_session(entry)
    local rows = Review.rows(Review.refresh(s).files["tracked.lua"])
    assert.equal("you", rows[#rows].actor)
    Review.forget(entry)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("tracks the contributor on each side of a mixed hunk", function()
    local Review = require("weave.review")
    write(root .. "/f", { "first", "second", "third" })
    local s = Review.new(root)
    Review.record(s, root .. "/f", { "first", "second", "third" }, { "agent", "second", "third" }, "agent")
    Review.record(s, root .. "/f", { "agent", "second", "third" }, { "agent", "user", "third" }, "you")
    write(root .. "/f", { "agent", "user", "other" })
    local rows = Review.rows(Review.refresh(s).files.f)
    local tags = {}
    for _, row in ipairs(rows) do if row.actor then tags[row.text] = row.actor end end
    assert.same({ ["-first"]="agent", ["-second"]="you", ["-third"]="unknown",
      ["+agent"]="agent", ["+user"]="you", ["+other"]="unknown" }, tags)
  end)

  it("includes independent Git bases for repositories below a non-Git root", function()
    local Review = require("weave.review")
    for _, name in ipairs({ "a", "a/nested", "b" }) do
      local dir = root .. "/" .. name
      write(dir .. "/file", { name })
      local function git(...)
        local cmd = { "git", "-C", dir, "-c", "user.name=Review", "-c", "user.email=test@example.org" }
        vim.list_extend(cmd, {...})
        assert.equal(0, vim.system(cmd):wait().code)
      end
      git("init", "-q", "-b", "main")
      git("add", "file")
      git("commit", "-qm", "baseline")
      git("branch", "parent")
      git("branch", "--set-upstream-to=parent")
      write(dir .. "/file", { "before session" })
    end
    local s = Review.new(root)
    local result = Review.refresh(s)
    assert.same({ "a/file", "a/nested/file", "b/file" }, result.paths)
    assert.equal("a/nested\n", result.files["a/nested/file"].before)
    local rows = Review.rows(result.files["a/file"])
    assert.equal("Git only", rows[#rows].actor)
    s.include_git = false
    assert.equal(0, #Review.refresh(s).paths)
  end)

  it("renders the Git checkbox before its label and toggles it with Return", function()
    local state = require("weave.review").new(root)
    local view = require("weave.view.review").open(state)
    local row = vim.fn.search("Include Git changes", "w")
    local checked = vim.trim(vim.api.nvim_get_current_line())
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
    local unchecked = vim.trim(vim.api.nvim_get_current_line())
    view.close()
    assert.is_true(row > 0)
    assert.equal("[x] Include Git changes", checked)
    assert.equal("[ ] Include Git changes", unchecked)
    assert.is_false(state.include_git)
  end)

  it("finds no Git bases when Git is unavailable", function()
    local path = vim.env.PATH
    vim.env.PATH = root
    local ok, repos = pcall(require("weave.review.git").discover, root)
    vim.env.PATH = path
    assert.is_true(ok)
    assert.same({}, repos)
  end)

  it("attributes a Weave edit to a file without a final newline", function()
    local Review = require("weave.review")
    local path = root .. "/noeol"
    vim.fn.writefile({ "before" }, path, "b")
    local entry = { session = { get_store = function(self) return self end,
      permissions = function() return { project_root = function() return root end } end } }
    Review.watch(entry)
    require("weave.tools.fs").edit.handler({ path = path, old_string = "before", new_string = "agent" },
      { caller = { session = entry.session } })
    local rows = Review.rows(Review.refresh(Review.for_session(entry)).files.noeol)
    local changed = {}
    for _, row in ipairs(rows) do if row.actor then changed[row.text] = row.actor end end
    Review.forget(entry)
    assert.same({ ["-before"] = "agent", ["+agent"] = "agent" }, changed)
  end)

  it("keeps a standalone review scoped to its source directory and cleans up after closing one pane", function()
    vim.cmd.tabnew()
    vim.cmd("lcd " .. vim.fn.fnameescape(root))
    local weave = require("weave")
    write(root .. "/f", { "before" })
    weave.checkpoint()
    write(root .. "/f", { "after" })
    local v = weave.review()
    assert.truthy(v.result.files.f)
    vim.cmd("tcd " .. vim.fn.fnameescape(vim.fs.dirname(root)))
    vim.cmd("lcd " .. vim.fn.fnameescape(vim.fs.dirname(root)))
    assert.equal(v, weave.review())
    vim.api.nvim_win_close(v.list.winid, false)
    assert.is_true(vim.wait(1000, function() return not vim.api.nvim_tabpage_is_valid(v.tab) end))
    vim.cmd.tabclose()
  end)

  it("opens and reuses a Fibrous review tab and quotes deleted lines after closing it", function()
    local Review = require("weave.review")
    write(root .. "/old.lua", { "keep", "remove me" })
    local state = Review.new(root)
    local history = {}
    local store = { transcript = function() return history end }
    local session = { get_store = function() return store end }
    state.entry = { session = session }
    write(root .. "/another.lua", { "new file" })
    write(root .. "/old.lua", { "keep" })
    local origin = vim.api.nvim_get_current_tabpage()
    local View = require("weave.view.review")
    local v = View.open(state)
    assert.is_true(origin ~= v.tab)
    assert.equal(v.tab, vim.api.nvim_get_current_tabpage())
    assert.equal(v, View.open(state))
    assert.equal("another.lua", v.path)
    v.select("old.lua")
    local buf = v.detail.bufnr
    vim.api.nvim_set_current_win(v.detail.winid)
    local line = vim.fn.search("remove me", "w")
    assert.is_true(line > 0)
    local c = assert(require("weave.feedback").add({bufnr=buf, range={lnum=line}, body="Keep this."}))
    write(root .. "/old.lua", { "keep", "replacement" })
    assert.is_false(require("weave.feedback_store").resolve(c).orphaned)
    v.refresh()
    assert.is_true(require("weave.feedback_store").resolve(c).orphaned)
    v.close()
    assert.equal(origin, vim.api.nvim_get_current_tabpage())
    local Feedback = require("weave.feedback")
    assert.is_nil(Feedback.pending_message({ get_store = function() return {} end }))
    local message = assert(Feedback.pending_message(session))
    assert.truthy(message.text:find("-remove me", 1, true))
    message.on_dropped()
    local msg = require("weave.feedback_format").format({comments={c}})
    assert.truthy(msg:find("old.lua", 1, true))
    assert.truthy(msg:find("-remove me", 1, true))
    assert.truthy(msg:find("Keep this.", 1, true))
    require("weave.feedback_store").remove(c.id)
  end)
end)
