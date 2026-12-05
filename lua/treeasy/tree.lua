-- treeasy.tree — tree structure manipulation
local M = {}

local function notify_views(t, method, ...)
  if not t then return end
  -- Iterates over a copy: a view may detach itself during the callback.
  local views = { unpack(t.views) }
  for _, view in ipairs(views) do
    view[method](view, ...)
  end
end

local function get_tree(node)
  local root = M.get_root(node)
  return root and root.tree
end

---Create a new tree.
---@param opts { class: string, root: table }
---@return table tree
function M.new(opts)
  opts = opts or {}
  local t = {
    class        = opts.class or "default",
    root         = opts.root,
    views        = {},
    -- open_text(node) / collapsed_text(node): optional tree-level text overrides
    open_text     = nil,
    collapsed_text = nil,
  }
  if opts.root then
    opts.root.parent = nil
    opts.root.tree   = t
  end
  return t
end

---Replace old with new_node (nil = delete).
---@param old table
---@param new_node table|nil
function M.replace_node(old, new_node)
  local parent  = old.parent
  local is_root = (parent == nil and old.tree ~= nil)
  local t       = is_root and old.tree or get_tree(old)

  -- invalidate root node.
  old.parent = nil
  old.tree = nil

  if is_root then
    if new_node ~= nil then
      new_node.parent = nil
      new_node.tree   = t
      t.root          = new_node
    else
      t.root = nil
    end
  else
    local idx = old.index
    if parent.children then
      if new_node ~= nil then
        parent.children[idx] = new_node
        new_node.parent      = parent
        new_node.index       = idx
      else
        table.remove(parent.children, idx)
        for i = idx, #parent.children do
          parent.children[i].index = i
        end
      end
    end
  end

  notify_views(t, "on_replace_node", old, new_node)
end

---Insert node into parent.children at node.index.
---node.parent and node.index must be set before calling.
---@param node table
function M.insert_node(node)
  local parent = node.parent
  if parent == nil then return end
  if parent.children == nil then parent.children = {} end

  local idx = node.index
  if idx < 1 then idx = 1 end
  if idx > #parent.children + 1 then idx = #parent.children + 1 end
  node.index = idx

  table.insert(parent.children, idx, node)

  for i = idx + 1, #parent.children do
    parent.children[i].index = i
  end

  notify_views(get_tree(node), "on_insert_node", node)
end

---Replace the whole children list of node.
---Nodes present in both lists keep their view state (open flag, parse cache).
---Nodes absent from the new list are detached and their subtree is purged
---from every view.
---@param node     table
---@param children table[]
function M.set_children(node, children)
  local old  = node.children
  local keep = {}
  for i, child in ipairs(children) do
    child.parent = node
    child.index  = i
    keep[child]  = true
  end
  node.children = children

  local removed = {}
  if old then
    for _, child in ipairs(old) do
      if not keep[child] then
        child.parent = nil
        removed[#removed + 1] = child
      end
    end
  end

  notify_views(get_tree(node), "on_set_children", node, removed)
end

---Make the subtree of node match a list of specs (plain data tables).
---Each spec is matched against the existing children by key: a match reuses
---the existing node (view state kept) and passes it to opts.update; specs
---without match are turned into nodes by opts.create. Children left without
---spec are detached and opts.delete is called on every node of their subtree,
---children first.
---The match recurses into spec.children: a nil spec.children leaves the
---children of the node untouched, a table (possibly empty) is reconciled.
---Keys are stored in node.key, the n-th spec sharing a key gets "key#n", so
---keys are unique among siblings and usable by view:snapshot/restore.
---Views are notified once for the whole operation.
---@param node  table
---@param specs table[]
---@param opts  { key: fun(spec): string, create: fun(spec, parent): table, update: (fun(node, spec): boolean)|nil, delete: fun(node)|nil }
function M.reconcile(node, specs, opts)
  local removed, changed = {}, {}

  local function walk(parent, list)
    local pool = {}
    for _, child in ipairs(parent.children or {}) do
      if child.key ~= nil and pool[child.key] == nil then
        pool[child.key] = child
      else
        child.parent = nil
        removed[#removed + 1] = child
      end
    end

    local seen, out = {}, {}
    for i, spec in ipairs(list) do
      local k = opts.key(spec)
      local n = (seen[k] or 0) + 1
      seen[k] = n
      if n > 1 then k = k .. "#" .. n end

      local child = pool[k]
      if child then
        pool[k] = nil
        if opts.update and opts.update(child, spec) then
          changed[#changed + 1] = child
        end
      else
        child = opts.create(spec, parent)
        child.key = k
      end
      child.parent = parent
      child.index  = i
      out[i] = child
      if spec.children ~= nil then walk(child, spec.children) end
    end

    for _, child in ipairs(parent.children or {}) do
      if pool[child.key] == child then
        child.parent = nil
        removed[#removed + 1] = child
      end
    end
    parent.children = out
  end

  walk(node, specs)

  if opts.delete then
    local function drop(n)
      for _, child in ipairs(n.children or {}) do drop(child) end
      opts.delete(n)
    end
    for _, child in ipairs(removed) do drop(child) end
  end

  notify_views(get_tree(node), "on_reconcile", node, removed, changed)
end

---Notify views that node.text (or open/collapsed_text) has changed.
---@param node table
function M.update_node(node)
  notify_views(get_tree(node), "on_update_node", node)
end

---Walk up parent chain to the root node.
---@param node table
---@return table root
function M.get_root(node)
  local cur = node
  while cur.parent ~= nil do
    cur = cur.parent
  end
  return cur
end

---Return open/visibility state of node across all views.
---@param node table
---@return table  list of { view, is_open, is_visible }
function M.is_open(node)
  local t = get_tree(node)
  if not t then return {} end
  local result = {}
  for _, view in ipairs(t.views) do
    result[#result + 1] = {
      view       = view,
      is_open    = view.open[node] == true,
      is_visible = view:is_node_visible(node),
    }
  end
  return result
end

return M
