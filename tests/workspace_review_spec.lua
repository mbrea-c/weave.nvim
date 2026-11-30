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

  local function unavailable_file()
    local Workspace = require("weave.review.workspace")
    local Review = require("weave.review")
    for i = 1, 5 do write(root .. "/large" .. i, { string.rep("x", 1024 * 1024 - 1) }) end
    local state = Review.new(root)
    for path, value in pairs(state.journal.scan.files) do
      if value == Workspace.unavailable then return state, path end
    end
    error("Expected a file beyond the scan budget")
  end

  it("reports an unavailable preimage for an uncaptured external edit", function()
    local Review = require("weave.review")
    local s, name = unavailable_file()
    local path = root .. "/" .. name
    write(path, { "replacement" })
    local f = Review.refresh(s).files[name]
    assert.equal("Earlier version unavailable", Review.rows(f)[1].text)
    local view = require("weave.view.review").open(s)
    local list = table.concat(vim.api.nvim_buf_get_lines(view.list.bufnr, 0, -1, false), "\n")
    view.close()
    assert.truthy(list:find("M " .. name .. " +? -?", 1, true))
    local point = Review.checkpoint(s)
    write(path, { "again" })
    Review.choose(s, point)
    assert.equal("replacement\n", Review.refresh(s).files[name].before)
  end)

  it("keeps a missing preimage visible when an external edit precedes a tool edit", function()
    local Review = require("weave.review")
    local s, name = unavailable_file()
    local path = root .. "/" .. name
    write(path, { "external" })
    require("weave.tools.fs").edit.handler({ path = path, old_string = "external", new_string = "later" })
    assert.equal("Earlier version unavailable", Review.rows(Review.refresh(s).files[name])[1].text)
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
    Review.for_session(entry)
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

  it("serializes turn scans and keeps their request-time buffers, cutoffs and attribution", function()
    local Review = require("weave.review")
    local Async = require("weave.review.async")
    local Workspace = require("weave.review.workspace")
    local emit, release
    local entry = { session = { get_store = function(self) return self end,
      permissions = function() return { project_root = function() return root end } end,
      subscribe_events = function(_, cb) emit = cb; return function() end end } }
    for _, path in ipairs({ "external", "deleted", "agent", "buf" }) do write(root .. "/" .. path, { "base" }) end
    Review.watch(entry)
    local state = Review.for_session(entry)
    local buf = vim.fn.bufadd(root .. "/buf")
    vim.fn.bufload(buf)
    local samples, running, scan = {}, 0, Workspace.scan
    Workspace.scan = function(dir, previous, req, ignore)
      running = running + 1
      assert.equal(1, running)
      samples[#samples + 1] = { seq = req.point.seq, text = req.buffers.buf }
      if #samples == 1 then Async.wait(function(wake) release = wake end) end
      local result = scan(dir, previous, req, ignore)
      running = running - 1
      return result
    end
    local ok, err = pcall(function()
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "first" })
      emit({ kind = "turn_started" })
      assert.equal(0, #samples)
      assert.is_true(vim.wait(1000, function() return release ~= nil end))
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "second" })
      emit({ kind = "turn_finished" })
      assert.equal(1, #samples)
      vim.uv.sleep(20)
      write(root .. "/external", { "later" })
      vim.fn.delete(root .. "/deleted")
      write(root .. "/new", { "new" })
      Review.record(state, root .. "/agent", { "base" }, nil, "you")
      release()
      Review.await(state)
      assert.equal(2, #samples)
      assert.is_true(samples[1].seq < samples[2].seq)
      assert.equal("first\n", samples[1].text)
      assert.equal("second\n", samples[2].text)
      local files = state.journal.scan.files
      assert.equal("base\n", files.external)
      assert.equal("base\n", files.deleted)
      assert.is_nil(files.new)
      assert.is_nil(files.agent)
      assert.equal("second\n", files.buf)
      assert.equal(1, #state.journal.paths.agent)
      local result = Review.refresh(state)
      assert.equal("later\n", result.files.external.after)
      assert.is_nil(result.files.deleted.after)
      assert.equal("new\n", result.files.new.after)
    end)
    Workspace.scan = scan
    Review.forget(entry)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_true(ok, tostring(err))
  end)

  it("waits for earlier scans before sampling a manual refresh or checkpoint", function()
    local Review = require("weave.review")
    local Async = require("weave.review.async")
    local emit
    local entry = { session = { get_store = function(self) return self end,
      permissions = function() return { project_root = function() return root end } end,
      subscribe_events = function(_, cb) emit = cb; return function() end end } }
    write(root .. "/f", { "start" })
    Review.watch(entry)
    local state = Review.for_session(entry)
    for _, operation in ipairs({ "refresh", "checkpoint" }) do
      emit({ kind = "turn_started" })
      local complete, failure
      Async.run(function() return Review[operation](state) end, function(ok, result)
        complete = true
        if not ok then failure = result end
      end)
      assert.is_nil(complete)
      assert.equal(1, #state.journal.queue)
      vim.uv.sleep(20)
      write(root .. "/f", { operation })
      assert.is_true(vim.wait(3000, function() return complete end))
      assert.is_nil(failure)
      assert.equal(operation .. "\n", state.journal.scan.files.f)
    end
    Review.forget(entry)
  end)

  it("caps untracked contents on every scan, including newly discovered and rewritten files", function()
    local Review = require("weave.review")
    local Workspace = require("weave.review.workspace")
    local s = Review.new(root)
    local first
    for generation = 1, 2 do
      for i = 1, 6 do
        write(root .. "/" .. i, { string.rep(tostring(generation) .. i, 512 * 1024 - 1) })
      end
      local mark = Review.checkpoint(s)
      first = first or mark
      local scan = s.journal.scan
      assert.is_true(scan.untracked_bytes > 0 and scan.untracked_bytes <= 4 * 1024 * 1024)
      local omitted = 0
      for i = 1, 6 do
        if scan.files[tostring(i)] == Workspace.unavailable then omitted = omitted + 1 end
      end
      assert.equal(2, omitted)
    end
    Review.choose(s, first)
    assert.equal(6, #Review.refresh(s).paths)
  end)

  it("applies ordered workspace omission rules to disk and attributed edits", function()
    local Config = require("weave.config")
    local Review = require("weave.review")
    write(root .. "/build.toml", {})
    write(root .. "/cache/deep/log", { "hidden" })
    local prior = Config.review.ignore
    Config.review.ignore = {
      { match = "*", patterns = { "*.tmp" } },
      { match = { root_contains = "build.*" }, patterns = { "/cache/", "!keep.tmp" } },
      { match = { root_contains = "absent" }, patterns = { "visible" } },
    }
    local ok, err = pcall(function()
      local s = Review.new(root)
      for _, path in ipairs({ "cache/deep/log", "drop.tmp", "keep.tmp", "visible" }) do
        write(root .. "/" .. path, { "edit" })
        Review.record(s, root .. "/" .. path, nil, { "edit" }, "you")
      end
      assert.same({ "keep.tmp", "visible" }, Review.refresh(s).paths)
      assert.is_nil(s.journal.scan.disk["cache/deep/log"])
    end)
    Config.review.ignore = prior
    assert.is_true(ok, tostring(err))
  end)

  it("skips gitignored repository trees while keeping tracked files and explicit repository roots", function()
    local Review = require("weave.review")
    local inner = root .. "/build/embedded"
    write(inner .. "/source", { "inner" })
    write(root .. "/build/tracked", { "base" })
    local function git(dir, ...)
      local argv = { "git", "-C", dir }
      vim.list_extend(argv, { ... })
      assert.equal(0, vim.system(argv):wait().code)
    end
    git(root, "init", "-q")
    git(root, "add", "build/tracked")
    git(inner, "init", "-q")
    git(inner, "add", "source")
    write(root .. "/.gitignore", { "/build/" })
    local Async = require("weave.review.async")
    local fs, entered = Async.fs, false
    Async.fs = function(op, path, ...)
      if op == "fs_scandir" and path == root .. "/build" then entered = true end
      return fs(op, path, ...)
    end
    local ok, state = pcall(Review.new, root)
    Async.fs = fs
    assert.is_true(ok, tostring(state))
    assert.is_false(entered)
    assert.same({ root }, state.journal.scan.dirs)
    assert.is_nil(Review.before_write(inner .. "/source"))
    local tracked = root .. "/build/tracked"
    local finish = assert(Review.before_write(tracked))
    write(tracked, { "updated" })
    finish()
    local result = Review.refresh(state)
    assert.same({ "build/tracked" }, result.paths)
    assert.equal("agent", result.files["build/tracked"].events[1].actor)
    local child = Review.new(inner)
    assert.same({ inner }, child.journal.scan.dirs)
    local edit = assert(Review.before_write(inner .. "/source"))
    write(inner .. "/source", { "changed" })
    edit()
    assert.same({ "source" }, Review.refresh(child).paths)
    assert.same({ "build/tracked" }, Review.refresh(state).paths)
  end)

  it("uses nested gitignore rules for unsaved buffers and tool edits without a repository", function()
    local Review = require("weave.review")
    write(root .. "/.gitignore", { "*.log", "/out/" })
    write(root .. "/app/.gitignore", { "!keep.log", "/local/" })
    write(root .. "/app/drop.log", { "disk" })
    local buf = vim.fn.bufadd(root .. "/app/drop.log")
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "draft" })
    local state = Review.new(root)
    assert.is_nil(state.journal.scan.buffers["app/drop.log"])
    for _, path in ipairs({ "app/drop.log", "out/new", "app/local/new" }) do
      assert.is_nil(Review.before_write(root .. "/" .. path))
      Review.record(state, root .. "/" .. path, nil, { "edit" }, "you")
      assert.is_nil(state.journal.paths[path])
    end
    local allowed = root .. "/app/keep.log"
    local finish = assert(Review.before_write(allowed))
    write(allowed, { "keep" })
    finish()
    assert.same({ "app/keep.log" }, Review.refresh(state).paths)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("applies saved gitignore changes to open buffers and avoids phantom deletions", function()
    local Review = require("weave.review")
    local path = root .. "/generated"
    write(path, { "original" })
    local state = Review.new(root)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine" })
    assert.truthy(Review.refresh(state).files.generated)
    write(root .. "/.gitignore", { "/generated" })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "ignored" })
    assert.is_nil(Review.before_write(path, buf))
    assert.is_nil(Review.refresh(state).files.generated)
    assert.is_nil(state.journal.scan.files.generated)
    write(root .. "/.gitignore", {})
    assert.truthy(Review.before_write(path, buf))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("refreshes the tracked exception when Git force-adds or removes an ignored file", function()
    local Review = require("weave.review")
    local path = root .. "/generated"
    write(path, { "original" })
    write(root .. "/.gitignore", { "generated" })
    local function git(...)
      local args = { "git", "-C", root, "-c", "user.name=Review", "-c", "user.email=review@example.org" }
      vim.list_extend(args, { ... })
      assert.equal(0, vim.system(args):wait().code)
    end
    git("init", "-q")
    local s = Review.new(root)
    s.include_git = false
    assert.is_nil(Review.before_write(path))
    git("add", "-f", "generated")
    git("commit", "-qm", "tracked")
    assert.truthy(Review.before_write(path))
    Review.checkpoint(s)
    git("rm", "-q", "generated")
    local result = Review.refresh(s)
    assert.same({ "generated" }, result.paths)
    assert.equal("original\n", result.files.generated.before)
    assert.is_nil(Review.before_write(path))
    write(path, { "untracked again" })
    assert.is_nil(Review.refresh(s).files.generated)
  end)

  it("starts attributing edits in an already-open buffer when it becomes eligible", function()
    local Review = require("weave.review")
    write(root .. "/.gitignore", { "/output" })
    write(root .. "/output", { "first" })
    local buf = vim.fn.bufadd(root .. "/output")
    vim.fn.bufload(buf)
    local s = Review.new(root)
    write(root .. "/.gitignore", {})
    Review.checkpoint(s)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine" })
    local f = Review.refresh(s).files.output
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equal("you", f.events[#f.events].actor)
  end)

  it("checks the Git index in bulk for ignored buffers open at session start", function()
    local Review = require("weave.review")
    write(root .. "/.gitignore", { "*.log" })
    assert.equal(0, vim.system({ "git", "-C", root, "init", "-q" }):wait().code)
    local buffers = {}
    for i = 1, 12 do
      local path = root .. "/" .. i .. ".log"
      write(path, { "disk" })
      local buf = vim.fn.bufadd(path)
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "draft" })
      buffers[#buffers + 1] = buf
    end
    assert.equal(0, vim.system({ "git", "-C", root, "add", "-f", "1.log" }):wait().code)
    local system, lookups = vim.system, 0
    vim.system = function(argv, ...)
      if vim.tbl_contains(argv, "ls-files") and not vim.tbl_contains(argv, "--stage") then lookups = lookups + 1 end
      return system(argv, ...)
    end
    local ok, s = pcall(Review.new, root)
    vim.system = system
    for _, buf in ipairs(buffers) do vim.api.nvim_buf_delete(buf, { force = true }) end
    assert.is_true(ok, tostring(s))
    assert.same({ ["1.log"] = true }, s.journal.scan.buffers)
    assert.is_true(lookups <= 1)
  end)

  it("honors ancestor rules for a workspace rooted inside a repository", function()
    local Review = require("weave.review")
    assert.equal(0, vim.system({ "git", "-C", root, "init", "-q" }):wait().code)
    write(root .. "/.gitignore", { "/app/*.log" })
    write(root .. "/app/nested/.gitignore", { "*.tmp", "!keep.tmp" })
    local s = Review.new(root .. "/app")
    assert.is_nil(Review.before_write(root .. "/app/drop.log"))
    assert.is_nil(Review.before_write(root .. "/app/nested/drop.tmp"))
    for _, path in ipairs({ "nested/file.log", "nested/keep.tmp" }) do
      local finish = assert(Review.before_write(root .. "/app/" .. path))
      write(root .. "/app/" .. path, { "ok" })
      finish()
    end
    assert.same({ "nested/file.log", "nested/keep.tmp" }, Review.refresh(s).paths)
  end)

  it("removes a newly ignored nested repository from the timeline", function()
    local Review = require("weave.review")
    local dir = root .. "/vendor/lib"
    write(dir .. "/file", { "start" })
    local function git(...)
      local args = { "git", "-C", dir, "-c", "user.name=Review", "-c", "user.email=review@example.org" }
      vim.list_extend(args, { ... })
      assert.equal(0, vim.system(args):wait().code)
    end
    git("init", "-q")
    local state = Review.new(root)
    git("add", "file")
    git("commit", "-qm", "base")
    Review.refresh(state)
    local function has_git_event()
      for _, event in ipairs(Review.timeline(state)) do if event.kind == "git" then return true end end
      return false
    end
    assert.is_true(has_git_event())
    for _, event in ipairs(Review.timeline(state)) do
      if event.kind == "git" then Review.choose(state, event); break end
    end
    local seq = state.selected.seq
    write(root .. "/.gitignore", { "/vendor/" })
    assert.same({}, Review.refresh(state).repos)
    assert.is_false(has_git_event())
    assert.equal(seq, state.selected.seq)
    assert.truthy(vim.tbl_contains(Review.timeline(state), state.selected))
  end)

  it("uses a reachable repository's own gitignore for both disk and direct edits", function()
    local Review = require("weave.review")
    write(root .. "/.gitignore", { "*.log" })
    local dir = root .. "/component"
    write(dir .. "/own.log", { "baseline" })
    write(dir .. "/.gitignore", { "private" })
    assert.equal(0, vim.system({ "git", "-C", dir, "init", "-q" }):wait().code)
    local state = Review.new(root)
    assert.equal("baseline\n", state.journal.scan.files["component/own.log"])
    assert.is_nil(Review.before_write(dir .. "/private"))
    local finish = assert(Review.before_write(dir .. "/own.log"))
    write(dir .. "/own.log", { "edit" })
    finish()
    assert.equal("edit\n", Review.refresh(state).files["component/own.log"].after)
  end)

  it("matches gitignore anchoring, globstars, classes, escapes and excluded parents", function()
    local patterns = { "/root.*", "**/temp[[:digit:]].?", "**/sub/**/build/", "!**/build/visible",
      "logs/*", "!logs/keep", [[\#literal]], [[bang\!]], [[trailing\ ]], "日本語", "# comment" }
    local paths = { "root.a", "nested/root.a", "temp3.c", "a/temp4.h", "a/tempA.h", "sub/build/o",
      "x/sub/y/build/visible", "logs/other", "logs/keep", "#literal", "bang!", "trailing ", "日本語", "comment" }
    write(root .. "/.gitignore", patterns)
    assert.equal(0, vim.system({ "git", "-C", root, "init", "-q" }):wait().code)
    local matcher = require("weave.review.ignore").new(root, { { match = "*", patterns = patterns } })
    for _, path in ipairs(paths) do
      local check = vim.system({ "git", "-C", root, "check-ignore", "-q", "--", path }):wait()
      assert.equal(check.code == 0, matcher.ignores(path), path)
    end
  end)

  it("prunes ignored repositories and filters Git bases, unsaved buffers and tool preimages", function()
    local Config = require("weave.config")
    local Review = require("weave.review")
    local function git(dir, ...)
      local cmd = { "git", "-C", dir, "-c", "user.name=Review", "-c", "user.email=review@example.com" }
      vim.list_extend(cmd, { ... })
      assert.equal(0, vim.system(cmd):wait().code)
    end
    for _, name in ipairs({ "vendor/nested", "app" }) do
      local dir = root .. "/" .. name
      for _, file in ipairs({ "public", "hidden.log", "logs/drop", "logs/keep.md", "cache/hidden" }) do write(dir .. "/" .. file, { "base" }) end
      git(dir, "init", "-q", "-b", "main")
      git(dir, "add", ".")
      git(dir, "commit", "-qm", "before")
      git(dir, "branch", "upstream")
      git(dir, "branch", "--set-upstream-to=upstream")
      vim.fn.delete(dir .. "/hidden.log")
      for _, file in ipairs({ "logs/drop", "logs/keep.md", "public", "cache/hidden" }) do write(dir .. "/" .. file, { "after" }) end
    end
    local path = root .. "/app/logs/drop"
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "private draft" })
    local prior = Config.review.ignore
    Config.review.ignore = { { match = "*", patterns = { "/vendor/", "cache/", "*.log", "**/logs/*", "!**/logs/keep.md" } } }
    local ok, err = pcall(function()
      local state = Review.new(root)
      assert.same({ root .. "/app" }, state.journal.scan.dirs)
      assert.same({ ":(exclude,literal)cache" }, state.journal.scan.excludes[root .. "/app"])
      assert.is_nil(state.journal.scan.buffers["app/logs/drop"])
      assert.is_nil(Review.before_write(path, buf))
      assert.same({ "app/logs/keep.md", "app/public" }, Review.refresh(state).paths)
    end)
    Config.review.ignore = prior
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.is_true(ok, tostring(err))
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
    assert.is_true(vim.wait(3000, function() return vim.api.nvim_get_current_win() ~= v.list.winid end))
    assert.equal(0, vim.fn.search("Checkpoint now\\|Git base for", "nw"))
    assert.is_true(vim.fn.search("[0-9a-f]\\{10} .*Git", "w") > 0)
    pick("Session start")
    assert.is_true(vim.wait(3000, function() return v.result.files.f.before == "at start\n" end))
    assert.equal("at start\n", v.result.files.f.before)
    pick("Session point")
    pick("first revision")
    assert.is_true(vim.wait(3000, function() return v.result.files.f.before == "first\n" end))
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
      assert.is_true(vim.wait(3000, function() return View.current() and View.current() ~= a end))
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
    assert.is_true(vim.wait(3000, function() return vim.trim(vim.api.nvim_get_current_line()) == "[ ] Include Git changes" end))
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
