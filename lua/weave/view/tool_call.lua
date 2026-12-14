-- How a tool call draws in the transcript, and the registry that lets someone
-- else decide instead.
--
-- `Entry` is the default rendering, split into three subrenderers it takes as
-- optional props:
--
--   render_header    the [+]/[-] control (toggles expansion), tag, and title
--                    (the tag is the ACP kind, or `w:<tool>` for a call that
--                    went through weave's own clankbox suite — see M.tool_tag;
--                    a weave tool's title is its meaningful argument — path,
--                    command, pattern — not its bare MCP name, see M.tool_title)
--   render_body      directly under the header, ALWAYS visible (the edit diff
--                    lives here) — the call's primary display
--   render_metadata  the <CR>-toggleable detail: kind, file, status, raw
--                    input/output, content body
--
-- Overriding one part is composition, not configuration: delegate to `Entry`
-- with the one subrenderer swapped and you keep the rest.
--
--   ToolCall.register({
--     name = "my.plugin:tasks",
--     match = function(block) return block.input and block.input.command ~= nil end,
--     render = function(_, props)
--       return { comp = ToolCall.Entry, props = vim.tbl_extend("force", props, { render_body = MyBody }) }
--     end,
--   })
--
-- Don't delegate to `Entry` at all and you own the whole entry — there is no
-- flag for that, it falls out of `render` being an ordinary component.
--
-- ── The identity problem: match is a predicate, because there is no name ────
--
-- ACP tool calls DO NOT CARRY A TOOL NAME. The wire shape is toolCallId /
-- title / kind / status / content / locations / rawInput / rawOutput (see
-- weave.acp.ToolCallBase): `kind` is a coarse ToolKind enum shared by every
-- tool of that shape, and `title` is agent-authored prose that providers word
-- differently and localize. Neither is a stable key, so there is deliberately
-- no `match = "task_start"` form — it would be a lie about what we can
-- observe. A matcher gets the whole normalized block and duck-types, usually
-- on rawInput shape. `_meta` (ACP's extension slot) is carried through onto
-- the block as `meta`; it is the one place a provider could ever put a real
-- tool name, so a name-based match becomes possible the day one does.
--
-- One provider already gets there by another route: codex reports MCP calls
-- as an envelope, so `block.mcp` holds `{ server, tool }` when the provider
-- sent one (weave.acp.acp_client unwraps it at the boundary). `block.input`
-- is the tool's own ARGUMENTS either way, so a matcher written against
-- argument shape keeps working everywhere — but where `block.mcp` exists it
-- is the better key, and M.weave_tool prefers it.
--
-- ── Precedence ─────────────────────────────────────────────────────────────
--
-- Matchers run in priority order, HIGHEST FIRST; ties break on most-recently
-- registered. Priority defaults to 0 and exists because registration order is
-- decided by plugin load order, which nobody controls — without it, two
-- plugins that both match `kind = "execute"` would silently fight, and which
-- one won could change between restarts. Set it explicitly when you mean to
-- outrank someone: weave's own renderers register at 0, so a plugin at 10
-- reliably wins and one at -10 reliably yields.
--
-- No match, or a matcher that throws, falls through to the builtin rendering
-- silently. This is a user extension point; a bad predicate is a config bug,
-- not a reason to stop drawing the conversation.

local ui = require("fibrous.inline.components")
local Diff = require("weave.view.diff")
local Logger = require("weave.utils.logger")
local Theme = require("weave.view.theme")
local ToolIdent = require("weave.tool_ident")

local M = {}

--- @class weave.view.ToolRenderer
--- @field name string Unique id; re-registering the same name replaces it
--- @field match fun(block: table): boolean Predicate over the normalized tool-call block
--- @field render fun(ctx: table, props: weave.view.ToolCallProps): table A fibrous component
--- @field priority? integer Higher wins; ties break newest-first (default 0)

--- What every renderer and subrenderer is handed. `block` is the tool call out
--- of the store (reference-stable, so `memo = true` still bails correctly).
--- @class weave.view.ToolCallProps
--- @field block table tool_call_id, kind, status, input, output, diff, body, file_path, argument, meta
--- @field store weave.store.SessionStore The owning session store
--- @field record? table Stable transcript entry metadata (when rendered in a conversation)
--- @field expanded boolean Whether the user has expanded this call
--- @field awaiting boolean Whether a permission request targets this call
--- @field show_diff boolean The show_diffs view pref
--- @field truncate_header? boolean Keep the header on one row, with a width-aware ellipsis
--- @field render_header? fun(ctx: table, props: weave.view.ToolCallProps): table
--- @field render_body? fun(ctx: table, props: weave.view.ToolCallProps): table|nil
--- @field render_metadata? fun(ctx: table, props: weave.view.ToolCallProps): table|nil

-- ── Registry ────────────────────────────────────────────────────────────────

--- @type weave.view.ToolRenderer[]
local registered = {}

--- Register a renderer, replacing any existing one with the same name (so a
--- plugin reloading itself doesn't stack duplicates).
--- @param spec weave.view.ToolRenderer
function M.register(spec)
  assert(type(spec) == "table", "tool renderer: spec must be a table")
  assert(type(spec.name) == "string" and spec.name ~= "", "tool renderer: `name` is required")
  assert(type(spec.match) == "function", "tool renderer: `match` must be a predicate over the tool-call block")
  assert(type(spec.render) == "function", "tool renderer: `render` must be a function")
  assert(spec.priority == nil or type(spec.priority) == "number", "tool renderer: `priority` must be a number")
  M.unregister(spec.name)
  registered[#registered + 1] = spec
end

--- @param name string
function M.unregister(name)
  for i, spec in ipairs(registered) do
    if spec.name == name then
      table.remove(registered, i)
      return
    end
  end
end

--- @return weave.view.ToolRenderer[] registration order (NOT match order)
function M.list()
  return registered
end

--- Drop every registration (setup re-runs, specs).
function M.reset()
  registered = {}
end

--- The renderer for `block`, or nil for the builtin rendering. See the
--- precedence note above: highest priority first, newest-registered breaks
--- ties, throwing matchers are logged and skipped.
--- @param block table
--- @return weave.view.ToolRenderer|nil
function M.resolve(block)
  local best, best_rank
  for i = #registered, 1, -1 do
    local spec = registered[i]
    local priority = spec.priority or 0
    -- `i` descending means the first spec seen at a given priority is the
    -- most recently registered one, so a strict > keeps it on a tie.
    if best_rank == nil or priority > best_rank then
      local ok, matched = pcall(spec.match, block)
      if not ok then
        Logger.debug(("tool_call: matcher '%s' errored: %s"):format(spec.name, tostring(matched)))
      elseif matched then
        best, best_rank = spec, priority
      end
    end
  end
  return best
end

-- ── Shared helpers ──────────────────────────────────────────────────────────

--- Collapse any newlines in agent-supplied single-line text (titles, kinds).
--- Multi-line CONTENT goes through paragraphs, which handle "\n"; headers are
--- one row by design, so a stray newline must not break them in two.
--- @param text string|nil
--- @return string
local function one_line(text)
  return (tostring(text or ""):gsub("[\r\n]+", " "))
end
M.one_line = one_line

--- The title for one of weave's OWN clankbox tools, derived from the call
--- ARGUMENTS (weave.tool_ident gives us the tool name; the args are the
--- block's rawInput). These arrive over MCP, so the agent-supplied title is
--- the bare endpoint name ("mcp__clankbox__weave_read"). It adds nothing to
--- the `[w:read]` tag, so the meaningful argument stands in for it: the
--- file path for read/write/edit/glob (glob's own root when it names one), the
--- pattern for grep, the command for task_start, the id for task_*. Returns
--- nil when the expected argument is absent, so the caller falls back to the
--- normal title chain rather than showing an empty or misleading header.
--- @param tool string weave tool name (read/write/edit/grep/glob/task_start/…)
--- @param input table|nil rawInput
--- @return string|nil
function M.weave_title(tool, input)
  if type(input) ~= "table" then
    return nil
  end
  local function str(key)
    local v = input[key]
    return type(v) == "string" and v ~= "" and v or nil
  end
  if tool == "read" or tool == "write" or tool == "edit" then
    local path = str("path")
    if path then return vim.fn.fnamemodify(path, ":~:.") end
    if type(input.buffer) == "string" or type(input.buffer) == "number" then return "buffer " .. input.buffer end
  elseif tool == "diagnostics" or tool == "document_symbols" or tool == "definition"
    or tool == "references" or tool == "hover" then
    local path = str("path") or str("root")
    if path then return vim.fn.fnamemodify(path, ":~:.") end
    if type(input.buffer) == "number" then return "buffer " .. input.buffer end
    return str("buffer") or (tool == "diagnostics" and "workspace" or nil)
  elseif tool == "workspace_symbols" then
    return str("query") or "workspace symbols"
  elseif tool == "subagent_create" then
    return str("name") or "new subagent"
  elseif tool == "subagent_list" then
    return input.recursive and "descendants" or "children"
  elseif tool:match("^subagent_") and type(input.subagent_id) == "number" then
    return "subagent " .. input.subagent_id
      .. (type(input.run_id) == "number" and (" / run " .. input.run_id) or "")
  elseif tool == "glob" then
    local pattern = str("pattern")
    local root = str("path")
    return pattern and (root and pattern .. " in " .. vim.fn.fnamemodify(root, ":~:.") or pattern)
  elseif tool == "grep" then
    return str("pattern")
  elseif tool == "task_start" then
    return str("command")
  elseif tool == "web_fetch" then
    return str("url")
  elseif tool == "task_status" or tool == "task_wait" or tool == "task_kill" then
    return input.id ~= nil and ("task " .. tostring(input.id)) or nil
  end
  return nil
end

--- Human-readable title for a tool call, with a fallback chain so the header
--- is never empty: a weave clankbox tool's meaningful argument (M.weave_title)
--- wins, since its agent-supplied title is only the MCP endpoint name; else
--- the agent-supplied title (carried as `argument`); else the file path; else
--- a last-resort id label. Verified against providers that omit the title
--- (e.g. OpenCode edits arrive with only kind + rawInput).
--- @param tc table ToolCallBlock
--- @return string title
function M.tool_title(tc)
  local weave_tool = M.weave_tool(tc)
  if weave_tool then
    local title = M.weave_title(weave_tool, tc.input)
    if title then
      return title
    end
  end
  if tc.argument and tc.argument ~= "" then
    return tc.argument
  end
  if tc.file_path and tc.file_path ~= "" then
    return vim.fn.fnamemodify(tc.file_path, ":~:.")
  end
  return "tool call " .. tc.tool_call_id
end

--- The weave tool behind a block, from whichever source the provider gave us.
---
--- Two sources, and the good one is rare: a provider that reports MCP calls as
--- an envelope (weave.acp.acp_client) NAMES the tool, which the ACP wire
--- format otherwise never does. That beats the correlation store outright —
--- weave.tool_ident is a bounded ring, so a busy turn can evict the record a
--- tag would otherwise rest on. Everyone else still goes through the store.
---
--- A public name from an envelope is only claimed as OURS when it is a tool
--- weave actually registers on its own server. It is shortened before
--- rendering. Another server's `grep` is not weave's grep, and tagging it
--- `w:` would be a lie about where the call went.
--- @param tc table ToolCallBlock
--- @return string|nil
function M.weave_tool(tc)
  local mcp = tc.mcp
  if mcp and type(mcp.tool) == "string" then
    local ok, Tools = pcall(require, "weave.tools")
    local short_name = ok and mcp.server == "clankbox" and Tools.short_name(mcp.tool) or nil
    if short_name then
      return short_name
    end
    return nil
  end
  return ToolIdent.lookup(tc.input)
end

--- The bracketed tag in a header. A call that went through weave's OWN
--- clankbox tool suite is tagged `w:<tool>` so it reads apart from the agent's
--- builtin `<kind>` tools at a glance; another MCP server's tool is tagged
--- `<server>:<tool>` when the provider named it, which is still far more use
--- than the coarse ACP kind. Everything else keeps the kind.
--- @param tc table ToolCallBlock
--- @param compact? boolean Omit the Weave prefix in a collected breakdown.
--- @return string
function M.tool_tag(tc, compact)
  local weave_tool = M.weave_tool(tc)
  if weave_tool then
    return compact and weave_tool or "w:" .. weave_tool
  end
  local mcp = tc.mcp
  if mcp and type(mcp.tool) == "string" then
    return one_line(mcp.server and (mcp.server .. ":" .. mcp.tool) or mcp.tool)
  end
  return one_line(tc.kind or "tool")
end

--- Max lines rendered for a single raw input/output block when expanded. MCP
--- results can be huge; cap them so one tool call can't flood the transcript.
--- The full value is always in the store.
M.RAW_BLOCK_MAX_LINES = 40

--- Max lines for an inline diff preview. The full edit is on disk once
--- applied; this is a preview, not the source of truth.
M.DIFF_PREVIEW_MAX_LINES = 60

--- One indented, dimmed metadata line ("    kind: execute").
local function meta_line(text)
  return { comp = ui.label, props = { text = text, style = { text_hl = "@comment" } } }
end

--- One "    │ " gutter'd content row that WRAPS instead of running off the
--- edge. The gutter is its own cell in a row, so continuation lines land under
--- the text rather than under the rail, and the rail marks where the block
--- starts.
---
--- Character wrap, not word wrap: these carry dumps, paths and command lines,
--- where indentation and inner spacing are information and re-flowing on word
--- boundaries would quietly rewrite them.
--- @param text string one physical line of content
--- @param hl? string highlight for the text (default: none)
local function gutter_row(text, hl)
  return {
    comp = ui.row,
    props = {},
    children = {
      { comp = ui.label, props = { text = "    │ ", style = { text_hl = "@comment" } } },
      { comp = ui.text, props = { text = text, wrap = "char", style = hl and { text_hl = hl } or nil } },
    },
  }
end

--- Append labels for a labeled, indented, truncated vim.inspect dump of an
--- arbitrary tool input/output table. No-op when the value is absent.
--- @param children table[] accumulator of component specs
--- @param label string e.g. "input" / "output"
--- @param value table|nil
local function append_raw_block(children, label, value)
  if value == nil then
    return
  end
  children[#children + 1] = meta_line("    " .. label .. ":")
  local lines = vim.split(vim.inspect(value), "\n")
  local shown = math.min(#lines, M.RAW_BLOCK_MAX_LINES)
  for i = 1, shown do
    children[#children + 1] = gutter_row(lines[i])
  end
  if #lines > shown then
    children[#children + 1] = meta_line(string.format("    │ … %d more lines", #lines - shown))
  end
end

-- Ellipsize rich header text at layout time, not against the selected window.
-- Walk display clusters so wide characters and combining accents stay intact.
local function ellipsize(parts, columns, hl)
  if columns < 1 then return "" end
  local width = require("fibrous.inline.width")
  local total = 0
  for _, part in ipairs(parts) do total = total + width.str(part[1]) end
  if total <= columns then return parts end
  local out, remaining = {}, columns - 1
  for _, part in ipairs(parts) do
    local shown = {}
    for cluster in width.clusters(part[1]) do
      local cells = width.char(cluster)
      if cells > remaining then
        if #shown > 0 then out[#out + 1] = { table.concat(shown), hl = part.hl } end
        out[#out + 1] = { "…", hl = hl }
        return out
      end
      shown[#shown + 1], remaining = cluster, remaining - cells
    end
    out[#out + 1] = { table.concat(shown), hl = part.hl }
  end
  return out
end

-- ── Default subrenderers ────────────────────────────────────────────────────

--- The header row: a status-colored [+]/[-] control, kind glyph + tag,
--- and title. Only the control toggles expansion (<CR>/click); the rest is
--- plain text. The tag is the ACP kind or `w:<tool>` for Weave's own tools.
--- @param props weave.view.ToolCallProps
function M.Header(_, props)
  local tc = props.block
  local effective_status = props.awaiting and "awaiting_permission" or (tc.status or "pending")
  local kind_icon = Theme.KIND_ICON[tc.kind or "other"] or Theme.KIND_ICON.other
  local disclosure = props.expanded and Theme.CHEVRON.expanded or Theme.CHEVRON.collapsed
  -- Header + [kind] tag share the status colour; the tag is bold so the tool
  -- type stays emphasized while the whole header signals state at a glance.
  local header_hl = Theme.HEADER_HL[effective_status] or "Function"
  local tag_hl = Theme.KIND_TAG_HL[effective_status] or "Function"
  local text = {
    { kind_icon, hl = header_hl },
    { "[" .. M.tool_tag(tc) .. "] ", hl = tag_hl },
    { one_line(M.tool_title(tc)), hl = header_hl },
  }
  local title_props = { grow = 1, wrap = "char", text = text }
  if props.truncate_header then
    title_props.wrap = false
    title_props.fill = function(columns) return ellipsize(text, columns, header_hl) end
  end

  return {
    comp = ui.row,
    props = { gap = 1, style = { padding = { left = 1 } } },
    children = {
      {
        comp = ui.button,
        props = {
          theme = false, label = disclosure, width = vim.api.nvim_strwidth(disclosure), height = 1,
          style = { text_hl = header_hl, _hover = { text_hl = tag_hl } },
          on_press = function()
            props.store:toggle_tool_call(tc.tool_call_id)
          end,
        },
      },
      {
        comp = ui.text,
        -- Only the disclosure is interactive, including when the title wraps.
        props = title_props,
      },
    },
  }
end

--- The always-visible body: for an edit, the inline diff, so what changed is
--- readable at a glance without expanding. Everything else has no body by
--- default — nil means "render nothing here".
--- @param props weave.view.ToolCallProps
--- @return table|nil
function M.Body(_, props)
  local tc = props.block
  if not tc.diff or props.show_diff == false then
    return nil
  end
  return {
    comp = Diff.Diff,
    props = {
      old = tc.diff.old,
      new = tc.diff.new,
      -- language inference only (view.diff keeps its header off); line
      -- numbers stay off because a diff block's extent is unknown here
      path = tc.file_path,
      max_lines = not props.expanded and M.DIFF_PREVIEW_MAX_LINES or nil,
      indent = "    ",
    },
  }
end

--- The expand-toggled detail: kind, file, status, then raw input/output (the
--- only detail MCP/other tools provide — they send no content/body) and the
--- content body lines.
--- @param props weave.view.ToolCallProps
function M.Metadata(_, props)
  local tc = props.block
  if tc.diff then return nil end
  local children = {}

  if tc.kind then
    children[#children + 1] = meta_line("    kind: " .. tc.kind)
  end
  if tc.file_path then
    children[#children + 1] = meta_line("    file: " .. tc.file_path)
  end
  children[#children + 1] = meta_line("    status: " .. (tc.status or "pending"))

  append_raw_block(children, "input", tc.input)
  append_raw_block(children, "output", tc.output)

  for _, body_line in ipairs(tc.body or {}) do
    -- A body element may itself contain newlines (it's content, not a label);
    -- split them out so each physical line keeps its own "│" gutter, and let
    -- gutter_row wrap whatever is too wide for the pane.
    for _, physical in ipairs(vim.split(body_line, "\n")) do
      children[#children + 1] = gutter_row(physical)
    end
  end

  return { comp = ui.col, props = {}, children = children }
end

-- ── The entry ───────────────────────────────────────────────────────────────

--- One tool call: header, body, and (when expanded) metadata, each drawn by
--- its default subrenderer unless the props override it.
---
--- Subrenderers mount as COMPONENTS rather than being called inline, so each
--- gets its own fibrous ctx and can hold state or subscribe to a store — a
--- body that streams live output is the case this exists for.
--- @param props weave.view.ToolCallProps
function M.Entry(_, props)
  local children = {
    { comp = props.render_header or M.Header, props = props },
    { comp = props.render_body or M.Body, props = props },
  }
  if props.expanded then
    children[#children + 1] = { comp = props.render_metadata or M.Metadata, props = props }
  end
  return { comp = ui.col, props = {}, children = children }
end

--- Mounts a registered renderer as a component, so its `render` gets a live
--- fibrous ctx. The pcall contains a throwing renderer to THIS entry: the
--- rest of the conversation keeps drawing, and the entry degrades to a
--- visible error instead of a blank hole.
--- @param props { spec: weave.view.ToolRenderer, inner: weave.view.ToolCallProps }
function M.RendererHost(ctx, props)
  local ok, tree = pcall(props.spec.render, ctx, props.inner)
  if not ok then
    return {
      comp = ui.label,
      props = {
        text = ("    [renderer '%s' failed: %s]"):format(props.spec.name, one_line(tree)),
        style = { text_hl = "ErrorMsg" },
      },
    }
  end
  return tree
end

--- The dispatcher the transcript mounts: a registered renderer if one matches
--- this block, else the builtin `Entry`.
---
--- Dispatch lives HERE and not inside `Entry` on purpose — an override that
--- delegates back to `Entry` (the whole point of the subrenderer props) would
--- otherwise re-resolve itself and recurse forever.
--- @param props weave.view.ToolCallProps
function M.Dispatch(_, props)
  local spec = M.resolve(props.block)
  if spec then
    return { comp = M.RendererHost, props = { spec = spec, inner = props } }
  end
  return { comp = M.Entry, props = props }
end

return M
