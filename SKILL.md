treeasy.nvim is a Neovim tree-view engine. It handles rendering, expand/collapse, keyboard/mouse events, and inline color/area tags. It provides no data backend — that is the responsibility of the plugin built on top of it.

To implement a tree, the steps are always the same: define a class, create nodes with their handlers, create the tree, open a window, call attach_tree.


STEP 1 — DEFINE THE CLASS

Register keymaps and colors for the class before or after attach_tree — live views are hot-patched immediately either way.

When shipping a plugin built on treeasy, always check before setting so that user config (set before your plugin loads) is not overwritten:

```lua
local treeasy = require("treeasy")

if not treeasy.get_keymap("myclass") then
  treeasy.set_keymap("myclass", {
    toggle_collapse = { "<CR>", "<2-LeftMouse>" },
    click           = { "<LeftRelease>" },
    open_rec        = { "e" },
    collapse_rec    = { "c" },
  })
end

if not treeasy.get_colors("myclass") then
  treeasy.set_colors("myclass", {
    dir  = "#7aa2f7",
    leaf = "#9ece6a",
    btn  = { fg = "#565f89", bold = true },
  })
end

if not treeasy.get_symbols("myclass") then
  treeasy.set_symbols("myclass", {
    mid = "├─ ", last = "└─ ", vert = "│  ", space = "   ",
  })
end
```

The user can then override any of these in their init.lua before calling the plugin's setup function and their choices will be preserved.

`get_colors` returns nil if nothing has been set yet, and an empty table `{}` if set_colors was called with an empty table. Always compare against nil, not falsiness, when deciding whether to set defaults.


STEP 2 — CREATE NODES

Each node is a table created by `treeasy.node.new()`. Business data fields are set directly on the table. Displayed text is computed by `open_text` and `collapsed_text` functions — never mutated directly. Call `tree_m.update_node(node)` to notify views after changing data that affects the label.

`open_text` and `collapsed_text` receive `(node, view)`. The view is the second argument — use it to read per-view state (e.g. which buffer is current). Define these as shared module-level functions, not closures per node:

```lua
local tree_m = treeasy.tree
local node_m = treeasy.node

local function open_text(node, view)
  return { "<c:dir>" .. node.name .. "</c>  <a:toggle>[-]</a>" }
end

local function collapsed_text(node, view)
  return { "<c:dir>" .. node.name .. "</c>  <a:toggle>[+]</a>" }
end

local function on_open(node, view, ctx)
  -- fires before re-render — populate children here
  if node.children ~= nil then return end
  node.children = {}
  for i, item in ipairs(fetch_items(node)) do
    local child = node_m.new({ parent = node, index = i })
    child.name           = item.name
    child.open_text      = open_text
    child.collapsed_text = collapsed_text
    child.handler["open"]  = on_open
    child.handler["click"] = on_click
    node.children[i] = child
  end
end

local function on_click(node, view, ctx)
  for _, area in ipairs(ctx.areas) do
    if area == "toggle" then
      view:_handle_event("toggle_collapse", node, ctx)
      return
    end
  end
end
```

Define `on_open`, `on_click` etc. as shared local functions, then assign them to `node.handler`. Never create a closure per node — one function shared by all nodes of the same type is the right pattern.


STEP 3 — TREE STRUCTURE (MULTI-ROOT)

For a tree with a header and a visible root, use a ghost node as the tree root. A ghost node is invisible — its children appear without indentation, as if they were multiple independent roots side by side.

```lua
local ghost  = node_m.new(); ghost.ghost = true
local header = node_m.new({ text = { "<c:btn>  My Plugin  </c>" } })
local root   = node_m.new()
root.name           = "root"
root.open_text      = open_text
root.collapsed_text = collapsed_text
root.handler["open"]  = on_open
root.handler["click"] = on_click

ghost.children = { header, root }
header.parent = ghost; header.index = 1
root.parent   = ghost; root.index   = 2

local t = tree_m.new({ class = "myclass", root = ghost })
```

For a simple tree without a header, pass the root node directly:

```lua
local t = tree_m.new({ class = "myclass", root = root })
```

Ghosts can be nested freely. Each ghost level collapses the indentation of its children to its own level. This is useful for multi-section layouts where each section has its own header and content:

```lua
-- ghost (tree root)
--   plugin_header
--   section_ghost   ← ghost, groups header + content at same indent level
--     section_header
--     content_ghost ← another ghost, content appears at section level
--       file1
--       file2

local section_ghost = node_m.new(); section_ghost.ghost = true
local content_ghost = node_m.new(); content_ghost.ghost = true
content_ghost.children = { file1, file2 }
section_ghost.children = { section_header, content_ghost }
```


STEP 4 — ATTACH TO A WINDOW

`attach_tree` creates a buffer, configures the window (no number, no wrap, scrolloff=0, conceallevel=0, cursorline=false) and returns the View.

```lua
vim.cmd("topleft 35vsplit")
local view = treeasy.attach_tree(vim.api.nvim_get_current_win(), t)
view:set_open(root, true)   -- expand root on startup
```


UPDATING THE TREE

All structural changes go through `tree_m.*` functions. They automatically notify attached views, which schedule a debounced re-render.

```lua
-- Update a node's displayed text
node.name = "new name"
tree_m.update_node(node)

-- Insert a node (node.parent and node.index must be set first)
local child = node_m.new({ parent = parent_node, index = 1 })
child.name = "new child"
tree_m.insert_node(child)

-- Replace a node (pass nil to delete)
tree_m.replace_node(old_node, new_node)

-- Replace the whole children list (reused child tables keep their open state,
-- removed ones are purged from the views)
tree_m.set_children(parent_node, { child_a, child_b })

-- Make a subtree match data: specs are matched with the existing children by
-- key (stored in node.key), matching nodes are reused and passed to update,
-- missing ones are built by create, removed ones are passed to delete
-- (children first). Recurses into spec.children; nil leaves the children of
-- the node untouched.
tree_m.reconcile(parent_node, specs, {
  key    = function(spec) return spec.name end,
  create = function(spec, parent) return make_node(spec) end,
  update = function(n, spec) n.size = spec.size; return true end,  -- true: text changed
  delete = function(n) release(n) end,
})
```

Never mutate `node.children` directly without going through tree_m — views would not be notified.

Exception: mutating `node.children` on a ghost root (e.g. appending a new section at runtime) is safe if followed immediately by `tree_m.update_node(ghost)`. This notifies views that the ghost's subtree has changed. Do not call `tree_m.insert_node` in addition — that would double-insert the node. Nodes removed this way keep their view state until `view:prune_state()` is called; `tree_m.set_children` purges them immediately.

```lua
-- Append a node to a ghost's children at runtime:
local idx  = #ghost.children + 1
local node = node_m.new({ parent = ghost, index = idx })
node.name  = "new section"
ghost.children[idx] = node
tree_m.update_node(ghost)  -- notify views — do NOT also call insert_node
```


TEXT AND TAGS

Text returned by `open_text`/`collapsed_text` may contain inline tags:

```
<c:colorname>text</c>    apply a highlight group registered for the class
<a:areaname>text</a>     define a clickable area
<indent>                 place the tree prefix here
```

Tags may be nested freely. In the `click` handler, `ctx.areas` contains all area names whose range contains the cursor position. This is the mechanism for implementing buttons inside labels.

The tree prefix (indentation and symbols) goes at the first `<indent>` tag of a line, at its start without one. The text before the tag forms a left column (status signs, counters…), aligned when it has the same width on every line.

```lua
node.open_text = function(node, view)
  return {
    "<c:dir>" .. node.name .. "</c>"
    .. "  <a:collapse><c:btn>[-]</c></a>"
    .. "  <a:delete><c:warn>[x]</c></a>"
  }
end

node.handler["click"] = function(node, view, ctx)
  for _, area in ipairs(ctx.areas) do
    if area == "collapse" then
      view:_handle_event("collapse", node, ctx)
    elseif area == "delete" then
      tree_m.replace_node(node, nil)
    end
  end
end
```

`ctx.label_pos.col_index` is -1 if the cursor is on the tree prefix (├─), -2 if it is after the label (trailing space).


NAVIGATING TO A NODE

`view:goto_node(node)` opens all ancestors of the node, schedules a render, and scrolls to the node in a post-render callback. It is safe to call on a node that is not yet visible — ancestors will be expanded first.

Use `view:is_node_visible(node)` to check whether a node is currently rendered (all ancestors open) before deciding to scroll. This avoids unnecessary scrolling when the node is already on screen:

```lua
if not view:is_node_visible(target) then
  view:goto_node(target)
end
```

Note: `goto_node` requires the node to already exist in the tree. For lazy trees, you must first trigger loading of all ancestor directories before calling it. Use `view:set_open(ancestor, true)` on each ancestor in order from root to parent — this fires the `open` handler synchronously (before re-render), which populates children. Once all ancestors are loaded, their children are in memory and `goto_node` can find the target.

SAVING AND RESTORING THE VIEW STATE

`view:snapshot({ key = fn })` returns a plain, serializable table with the open nodes, the view root and the cursor. `view:restore(snap, { key = fn })` applies it, opening nodes top-down through their `open` handlers. Nodes are matched by the chain of `key(node)` values from the tree root; the default key is `node.key`, otherwise the sibling index. Give nodes a stable key (path, id) when the snapshot must survive a Neovim restart (`:mksession`).

```lua
vim.api.nvim_create_autocmd("SessionWritePre", { callback = function()
  vim.g.MyTreeState = vim.json.encode(view:snapshot({ key = function(n) return n.path end }))
end })
```


PROGRAMMATIC OPEN AND LAZY LOADING

`view:set_open(node, true)` fires the node's `open` handler synchronously before scheduling a re-render. This is the correct way to trigger lazy loading programmatically:

```lua
-- Expand a directory and load its children without cursor interaction:
view:set_open(dir_node, true)
-- dir_node.children is now populated (if on_open populated it)
```

This is distinct from `view:send_event("open", node)`, which also fires the handler but goes through the full event dispatch path. Prefer `set_open` for programmatic use.


RECURSIVE EXPAND / COLLAPSE

The `open_rec` and `collapse_rec` events are forwarded to the node's handler. Default handlers (installed by `node.new()`) recurse via `send_event`, so each node's own handler is called — safe for lazy trees. Override to add cycle detection or conditional stopping:

```lua
local visited = {}
node.handler["open_rec"] = function(n, view, ctx)
  if visited[n] then return end
  visited[n] = true
  view:send_event("open", { node = n, label_pos = ctx.label_pos })
  if n.children then
    for _, child in ipairs(n.children) do
      view:send_event("open_rec", child)
    end
  end
end
```


IMPORTANT RULES

Never call `view:_render()` directly. Use `view:schedule_render()` to force a render, or `view:schedule_render(cb)` to run code after the next render (e.g. scrolling).

Never touch `node.internal`. It is reserved for the rendering engine.

All renders are deferred — modifications arriving within the render delay (20 ms or more) produce a single render. `view:dispatch()` flushes it, so user actions render immediately; call `view:flush()` to do the same from other code.

To debug the tree structure: run `:TreeInspect` in the view's buffer to open a split with the full tree table (circular references are detected and shown as `<circular ref>`).
