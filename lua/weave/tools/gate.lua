-- The permission gate over weave's MCP tool suite (design-agent-sandbox.md,
-- phase 1): every def registered into clankbox is wrapped so the call first
-- resolves through the client-side engine (weave.permissions) as
-- weave:<tool> plus the concrete resource. The wrapped def is ALWAYS async —
-- an "ask" outcome must be able to answer after the user does.
--
--   allow — run the tool unchanged (a sync throw still lands in clankbox's
--           pcall, so error reporting matches an ungated tool).
--   deny  — answer an isError result naming the action and the preset, so
--           the agent knows the client refused and can route around it.
--   ask   — enqueue a synthetic, ACP-shaped permission request into the
--           current session's store: the sidebar renders it and ;;1..;;4
--           answer it exactly like an agent-side request. Anything but an
--           allow option (including a drain's nil) refuses the call, and the
--           two "always" options additionally record a grant.
--
-- Under the three legacy presets everything client-side resolves allow, so
-- the gate is inert there — the agent-side ACP flow already mediates these
-- calls as acp:* actions. It comes alive under the sandboxed_* presets,
-- where weave's tools stop being exempt from the confinement a sandbox
-- sandbox was turned on for.

local Permissions = require("weave.permissions")

local M = {}
local next_permission = 0

--- Bound callers carry host-authenticated identity and a revocation check.
--- nil context is reserved for trusted direct Lua calls and test seams.
function M.valid(ctx)
  local caller = ctx and ctx.caller
  if not caller then return true end
  return type(caller.valid) == "function" and caller.valid() and caller.session ~= nil
end

function M.policy(ctx)
  return ctx and ctx.caller and ctx.caller.session:permissions() or Permissions
end

function M._ask_store(ctx)
  if ctx and ctx.caller then
    return M.valid(ctx) and ctx.caller.session:get_store() or nil
  end
  local ok, Registry = pcall(require, "weave.registry")
  if not ok then
    return nil
  end
  local entry = Registry.selected() or Registry.list()[1]
  return entry and entry.session:get_store() or nil
end

--- @param text string
--- @return table result MCP isError result (clankbox passes it through)
local function refusal(text)
  return { content = { { type = "text", text = text } }, isError = true }
end

--- @param action weave.permissions.Action
--- @return string
local function describe(action)
  if action.resource then
    return ("%s (%s)"):format(action.tool, action.resource)
  end
  return action.tool
end

--- What an "always" answer actually commits to, said in the prompt rather
--- than in documentation nobody reads: the grant is project-wide inside the
--- project and path-exact outside it.
--- @param action weave.permissions.Action
--- @param verb "Allow"|"Reject"
--- @return string
local function always_label(action, verb, policy)
  local rule = policy.grant_rule(action, "allow")
  if rule.resource == nil then
    return verb .. " always"
  end
  if rule.resource:find("${project}", 1, true) then
    return verb .. " for project"
  end
  return ("%s for %s"):format(verb, vim.fn.fnamemodify(rule.resource, ":~"))
end

--- The decision machinery, shared by wrap (weave's own tools), middleware
--- (foreign clankbox tools) and the MCP proxy (wrapped third-party servers,
--- weave.mcp_proxy). `run` is what an allow MEANS to the caller: invoking
--- the handler, passing the call down clankbox's chain, or forwarding the
--- frame to the real server. `respond` receives an MCP result table (or
--- text) for the deny/refuse paths.
--- @param action weave.permissions.Action
--- @param title string prompt title
--- @param kind string|nil ACP ToolKind
--- @param run fun()
--- @param respond fun(ret: string|table)
--- @return function|nil cancel Remove a pending approval without answering it.
function M.mediate(action, title, kind, run, respond, ctx)
  if not M.valid(ctx) then return respond(refusal("permission denied: stale session context")) end
  local policy = M.policy(ctx)
  local decision, rule = policy.resolve(action)

  if decision == "allow" then
    return run() -- a sync throw propagates into clankbox's pcall
  end

  if decision == "deny" then
    -- A rule's `message` rides back with the refusal: this text is the one
    -- channel a deny has to the agent, so a preset can redirect ("use X
    -- instead") rather than only block.
    local text = ("permission denied: %s is blocked by the active weave permission preset %q"):format(
      describe(action),
      policy.active().name
    )
    if rule and rule.message then
      text = text .. " — " .. rule.message
    end
    return respond(refusal(text))
  end

  -- ask: surface through the session's existing permission queue
  local store = M._ask_store(ctx)
  if not store then
    return respond(
      refusal(
        ("permission not granted: %s requires approval but there is no active weave session to ask"):format(
          describe(action)
        )
      )
    )
  end
  next_permission = next_permission + 1
  local id = "weave-gate:" .. next_permission
  local finished = false
  store:enqueue_permission({
    -- Raised by weave rather than the agent, which is what makes the two
    -- "always" answers below consequential: they write into OUR permission
    -- store. The sidebar colours them on the strength of this flag — see
    -- sidebar.permission_option_hl.
    client_side = true,
    request = {
      toolCall = { toolCallId = id, title = title, kind = kind, rawInput = ctx and ctx.args },
      -- Four options, in ACP's own `kind` vocabulary so the sidebar
      -- renderer and the ;;1..;;9 answer keys need no changes. The
      -- "always" pair writes a grant into the permission overlay rather
      -- than redefining the active preset — see Permissions.grant_rule
      -- for why the scope is the project and not the exact resource.
      -- reject_always matters more here than in the ACP flow: under a
      -- sandbox mode weave's tools are the agent's only route to the
      -- filesystem, so "stop asking me AND stop trying" is a thing users
      -- want and currently cannot say.
      options = {
        { optionId = "allow_once", name = "Allow once", kind = "allow_once" },
        { optionId = "allow_always", name = always_label(action, "Allow", policy), kind = "allow_always" },
        { optionId = "reject_once", name = "Reject once", kind = "reject_once" },
        { optionId = "reject_always", name = always_label(action, "Reject", policy), kind = "reject_always" },
      },
    },
    respond = function(option_id)
      if finished then return end
      finished = true
      if not M.valid(ctx) then return respond(refusal("permission denied: stale session context")) end
      if option_id == "allow_always" then
        policy.add_grant(policy.grant_rule(action, "allow"))
      elseif option_id == "reject_always" then
        policy.add_grant(policy.grant_rule(action, "deny"))
      end
      if option_id ~= "allow_once" and option_id ~= "allow_always" then
        return respond(refusal(("permission not granted: the user declined %s"):format(describe(action))))
      end
      -- we're past clankbox's pcall now: contain tool errors ourselves,
      -- in its "Tool error:" isError shape
      local ok, err = pcall(run)
      if not ok then
        respond(refusal("Tool error: " .. tostring(err)))
      end
    end,
  })
  return function()
    if finished then return end
    finished = true
    store:remove_permission_for_tool_call(id)
  end
end

--- Gate the tools weave does NOT own: clankbox's own built-ins and other
--- plugins' registrations, which never pass through wrap and so reached the
--- agent unmediated. That made the sandbox decorative — exec_lua runs
--- arbitrary Lua in the UNSANDBOXED editor, which can read the masked
--- project and even switch the active preset.
---
--- weave's own tools pass straight through, since wrap already mediated them
--- and gating twice would prompt twice for one call. Everything else resolves
--- as mcp:<tool> with NO resource: a foreign tool's arguments have no schema
--- weave can read a resource out of, so rules key on the tool name alone.
--- @return fun(ctx: table, respond: fun(ret: string|table), next: fun())
function M.middleware()
  return function(ctx, respond, next)
    local ok, Tools = pcall(require, "weave.tools")
    if ok and Tools.OWNS[ctx.name] then
      return next()
    end
    M.mediate({ tool = "mcp:" .. ctx.name }, ("MCP tool %s"):format(ctx.name), "other", next, respond, ctx)
  end
end

--- Wrap a raw clankbox tool def behind the permission engine.
--- @param name string Stable short identity ("read", "task_start", ...),
---   without the public `weave_` prefix
--- @param def table The raw def (sync or async)
--- @param opts { resource?: fun(args: table, ctx?: table): string|nil, kind?: string }
---   resource extracts the action's resource from the call arguments; kind is
---   the ACP ToolKind shown for ask prompts (read/edit/execute/other).
--- @return table wrapped Always-async def with the same schema/description
function M.wrap(name, def, opts)
  opts = opts or {}
  return {
    description = def.description,
    inputSchema = def.inputSchema,
    annotations = def.annotations,
    async = true,
    handler = function(args, respond, ctx)
      -- nil context is the trusted, direct Lua test/API path. A protocol call
      -- always has a context and must carry host-authenticated ownership.
      if ctx and not ctx.caller then
        return respond(refusal("permission denied: authenticated session context required"))
      end
      -- Record which weave tool this is, keyed on the arguments, so the
      -- transcript header can tag the matching ACP block `w:<tool>` (the block
      -- itself carries no tool name). See weave.tool_ident. Recorded before the
      -- permission decision so even a denied call is still tagged as ours.
      require("weave.tool_ident").record(name, args)
      local action = { tool = "weave:" .. name, resource = opts.resource and opts.resource(args, ctx) or nil }
      local title = ("weave tool %s%s"):format(name, action.resource and (": " .. action.resource) or "")
      local function reply(ret)
        if not M.valid(ctx) then return respond(refusal("permission denied: stale session context")) end
        return respond(ret)
      end
      M.mediate(action, title, opts.kind, function()
        -- Buffer ids can acquire a different filename while an approval is
        -- pending. An approval for the old resource must not authorize it.
        if opts.resource and opts.resource(args, ctx) ~= action.resource then
          return reply(refusal("permission not granted: target changed during approval; retry the tool call"))
        end
        if def.async then
          def.handler(args, reply, ctx)
        else
          reply(def.handler(args, ctx))
        end
      end, respond, ctx)
    end,
  }
end

return M
