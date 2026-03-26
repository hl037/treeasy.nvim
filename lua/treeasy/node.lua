-- treeasy.node — node constructor and default handlers
local M = {}

local function default_open_rec(node, view, ctx)
  view:send_event("open", { node = node, label_pos = ctx.label_pos })
  if node.children then
    for _, child in ipairs(node.children) do
      view:send_event("open_rec", child)
    end
  end
end

local function default_collapse_rec(node, view, ctx)
  if node.children then
    for _, child in ipairs(node.children) do
      view:send_event("collapse_rec", child)
    end
  end
  view:send_event("collapse", { node = node, label_pos = ctx.label_pos })
end

---@param opts table
---@return table node
function M.new(opts)
  opts = opts or {}
  return {
    text           = opts.text     or { "" },
    handler        = opts.handler  or {
      open_rec     = default_open_rec,
      collapse_rec = default_collapse_rec,
    },
    children       = opts.children or nil,
    parent         = opts.parent   or nil,
    tree           = nil,
    index          = opts.index    or 1,
    open_text      = nil,
    collapsed_text = nil,
    ghost          = false,
    internal       = {},
  }
end

return M
