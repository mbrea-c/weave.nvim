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

  it("keeps historical bookmarks and shared edits inside each session's time window", function()
    local Review = require("weave.review")
    local path = root .. "/f"
    write(path, { "start" })
    local function entry(key)
      local session = { get_store = function(self) return self end,
        permissions = function() return { project_root = function() return root end } end }
      local e = { key = key, session = session }
      Review.watch(e)
      return e, Review.for_session(e)
    end
    local a, first = entry(1)
    write(path, { "middle" })
    local middle = Review.checkpoint(first, "After setup")
    local b, second = entry(2)
    write(path, { "end" })
    Review.agent_edit(path, { "middle" }, { "end" }, b.session)
    assert.equal("middle\n", Review.refresh(second).files.f.before)
    Review.choose(first, first.start)
    assert.equal("start\n", Review.refresh(first).files.f.before)
    Review.choose(first, middle)
    local f = Review.refresh(first).files.f
    assert.equal("middle\n", f.before)
    assert.truthy(Review.rows(f)[2].actor:find("#2", 1, true))
    assert.has_error(function() Review.choose(second, first.start) end)
    Review.forget(a)
    Review.forget(b)
  end)

  it("reports an unavailable preimage for an uncaptured external edit", function()
    local Review = require("weave.review")
    local path = root .. "/large"
    write(path, { string.rep("x", 600 * 1024) })
    local s = Review.new(root)
    write(path, { "replacement" })
    local f = Review.refresh(s).files.large
    assert.equal("Earlier version unavailable", Review.rows(f)[1].text)
    local view = require("weave.view.review").open(s)
    local list = table.concat(vim.api.nvim_buf_get_lines(view.list.bufnr, 0, -1, false), "\n")
    view.close()
    assert.truthy(list:find("M large +? -?", 1, true))
    local point = Review.checkpoint(s)
    write(path, { "again" })
    Review.choose(s, point)
    assert.equal("replacement\n", Review.refresh(s).files.large.before)
  end)

  it("keeps a missing preimage visible when an external edit precedes a tool edit", function()
    local Review = require("weave.review")
    local path = root .. "/large"
    write(path, { string.rep("x", 600 * 1024) })
    local s = Review.new(root)
    write(path, { "external" })
    require("weave.tools.fs").edit.handler({ path = path, old_string = "external", new_string = "later" })
    assert.equal("Earlier version unavailable", Review.rows(Review.refresh(s).files.large)[1].text)
  end)

  it("bookmarks the workspace observed at a turn boundary, including shell edits", function()
    local Review = require("weave.review")
    write(root .. "/f", { "start" })
    local emit
    local session = { get_store = function(self) return self end,
      permissions = function() return { project_root = function() return root end } end,
      subscribe_events = function(_, cb) emit = cb; return function() emit = nil end end }
    local entry = { session = session }
    Review.watch(entry)
    emit({ kind = "turn_started" })
    write(root .. "/f", { "turn one" })
    emit({ kind = "turn_finished" })
    local state = Review.for_session(entry)
    local finish = Review.timeline(state)[1]
    assert.equal("After turn 1", finish.label)
    Review.choose(state, finish)
    Review.bookmark(state, "Ready for review")
    write(root .. "/f", { "later" })
    assert.equal("turn one\n", Review.refresh(state).files.f.before)
    Review.choose(state, state.start)
    assert.equal("start\n", Review.refresh(state).files.f.before)
    Review.forget(entry)
    assert.is_nil(emit)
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
    assert.equal(1, result.files["a/file"].added)
    assert.equal(1, result.files["a/file"].deleted)
    s.include_git = false
    assert.equal(0, #Review.refresh(s).paths)
  end)

  it("fits a short timeline and its title without scrolling", function()
    local state = require("weave.review").new(root)
    local view = require("weave.view.review").open(state)
    local picker = view.choose_point()
    local rows = vim.api.nvim_buf_line_count(picker.bufnr)
    local height = vim.api.nvim_win_get_height(picker.winid)
    picker.unmount()
    view.close()
    assert.equal(rows + 1, height)
  end)

  it("selects a historical point and a Git commit through the review popovers", function()
    local function git(...)
      local args = { "git", "-C", root, "-c", "user.name=Review", "-c", "user.email=test@example.org" }
      vim.list_extend(args, {...})
      assert.equal(0, vim.system(args):wait().code)
    end
    git("init", "-q", "-b", "main")
    write(root .. "/f", { "first" })
    git("add", "f")
    git("commit", "-qm", "first revision")
    git("branch", "parent")
    git("branch", "--set-upstream-to=parent")
    write(root .. "/f", { "at start" })
    local Review = require("weave.review")
    local state = Review.new(root)
    write(root .. "/f", { "latest" })
    git("commit", "-qam", "second revision")
    local v = require("weave.view.review").open(state)
    local function pick(pattern)
      assert.is_true(vim.fn.search(pattern, "w") > 0)
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
    end
    assert.is_true(vim.fn.search("Checkpoint now", "w") > 0)
    pick("Compare from")
    assert.equal(0, vim.fn.search("Checkpoint now\\|Git base for", "nw"))
    assert.is_true(vim.fn.search("[0-9a-f]\\{10} .*Git", "w") > 0)
    pick("Session start")
    assert.equal("at start\n", v.result.files.f.before)
    pick("Session point")
    pick("first revision")
    assert.equal("first\n", v.result.files.f.before)
    assert.equal("latest", vim.fn.readfile(root .. "/f")[1])
    v.close()
  end)

  it("opens the selected conversation's own review and preserves the previous tab", function()
    local Registry = require("weave.registry")
    local Review = require("weave.review")
    local View = require("weave.view.review")
    local entries = {}
    local path = root .. "/shared"
    write(path, { "start" })
    for key, name in ipairs({ "Alpha", "Beta" }) do
      local history = {}
      local session = { get_store = function(self) return self end, transcript = function() return history end,
        permissions = function() return { project_root = function() return root end } end }
      entries[key] = { key = key, session = session, name = name }
      Review.watch(entries[key])
    end
    local list = Registry.list
    Registry.list = function() return entries end
    local ok, err = pcall(function()
      write(path, { "Beta edit" })
      Review.agent_edit(path, { "start" }, { "Beta edit" }, entries[2].session)
      local a = View.open(Review.for_session(entries[1]))
      local feedback = require("weave.feedback")
      local c = assert(feedback.add({ bufnr = a.detail.bufnr, range = { lnum = 2 }, body = "Discuss in Alpha" }))
      a.state.include_git = false
      a.choose_session()
      assert.is_true(vim.fn.search("Beta", "w") > 0)
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      local b = View.current()
      assert.equal(entries[2], b.state.entry)
      assert.is_true(b.tab ~= a.tab)
      b.choose_session()
      assert.is_true(vim.fn.search("Alpha", "w") > 0)
      vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
      assert.equal(a, View.current())
      assert.is_false(a.state.include_git)
      assert.is_nil(feedback.pending_message(entries[2].session))
      local message = assert(feedback.pending_message(entries[1].session))
      assert.truthy(message.text:find("Discuss in Alpha", 1, true))
      message.on_dropped()
      require("weave.feedback_store").remove(c.id)
    end)
    Registry.list = list
    for _, e in ipairs(entries) do
      local s = Review.for_session(e)
      if s.view then s.view.close() end
      Review.forget(e)
    end
    assert.is_true(ok, err)
  end)

  it("lists file status and net line counts, including empty files", function()
    local Review = require("weave.review")
    write(root .. "/mod.lua", { "old", "keep", "drop" })
    write(root .. "/gone.lua", { "bye" })
    local state = Review.new(root)
    write(root .. "/mod.lua", { "new", "keep" })
    write(root .. "/empty", {})
    write(root .. "/really-long-file-name-in-the-sidebar.lua", { "one", "two" })
    vim.fn.delete(root .. "/gone.lua")
    local view = require("weave.view.review").open(state)
    local list = table.concat(vim.api.nvim_buf_get_lines(view.list.bufnr, 0, -1, false), "\n")
    view.close()
    for _, row in ipairs({ "M mod.lua +1 -2", "D gone.lua +0 -1", "A empty +0 -0" }) do
      assert.truthy(list:find(row, 1, true), row)
    end
    assert.truthy(list:match("A really[^\n]+ %+2 %-0"))
  end)

  it("previews a file on Return while keeping the list cursor on its row", function()
    local state = require("weave.review").new(root)
    write(root .. "/a.txt", { "first" })
    write(root .. "/b.lua", { "return 42" })
    local view = require("weave.view.review").open(state)
    local row = vim.fn.search("b\\.lua", "w")
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
    local win = vim.api.nvim_get_current_win()
    local cursor = vim.api.nvim_win_get_cursor(view.list.winid)
    local detail = table.concat(vim.api.nvim_buf_get_lines(view.detail.bufnr, 0, -1, false), "\n")
    view.close()
    assert.truthy(detail:find("return 42", 1, true))
    assert.equal(view.list.winid, win)
    assert.equal(row, cursor[1])
  end)

  it("highlights the original and current source over their unified diff backgrounds", function()
    write(root .. "/code.lua", { "-- context", "-- removed comment" })
    local state = require("weave.review").new(root)
    write(root .. "/code.lua", { "-- context", "return 'added string'" })
    local view = require("weave.view.review").open(state)
    local at = require("tests.view.highlight_at")
    local removed = at(view.detail.bufnr, "removed comment")
    local added = at(view.detail.bufnr, "added string")
    local context = at(view.detail.bufnr, "context")
    view.close()
    local function hl(name) return vim.api.nvim_get_hl(0, { name = name, link = false }) end
    assert.equal(hl("@comment").fg, context.fg)
    assert.equal(hl("@comment").fg, removed.fg)
    assert.equal(hl("DiffDelete").bg, removed.bg)
    assert.equal(hl("@string").fg, added.fg)
    assert.equal(hl("DiffAdd").bg, added.bg)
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
