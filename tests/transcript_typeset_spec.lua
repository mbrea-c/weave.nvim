describe("transcript Markdown", function()
  it("paints sent prompts on their bubble and agent replies on the panel", function()
    local transcript = require("weave.view.transcript")
    local ui = require("fibrous.inline.components")
    local function find_preview(node)
      if node.comp == ui.typeset_markdown then return node.props end
      for _, child in ipairs(node.children or {}) do
        local result = find_preview(child)
        if result then return result end
      end
    end
    local props = { preview = {}, record = {id = "test"}, entry = {text = "sample"}, conceal = true }
    assert(find_preview(transcript.UserEntry(nil, props)).surface_hl == "WeaveUserBubble")
    assert(find_preview(transcript.AgentEntry(nil, props)).surface_hl == "WeavePanelSurface")
  end)
  it("selects a presentation independently for each panel", function()
    local settings = require("weave.settings")
    local a, b = settings.Store:new("view"), settings.Store:new("view")
    assert(a.state.transcript_markdown == "Formatted")
    a:set("transcript_markdown", "Typeset")
    assert(a.state.transcript_markdown == "Typeset" and b.state.transcript_markdown == "Formatted")
  end)
end)
