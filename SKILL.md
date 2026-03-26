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


STEP 2 — CREATE NODES

Each node is a table created by `treeasy.node.new()`. Business data fields are set directly on the table. Displayed text is computed by `open_text` and `collapsed_text` functions based on the node's open state in the view — never mutated directly. Call `tree_m.update_node(node)` to notify views after changing data that affects the label.

```lua
local tree_m = treeasy.tree
local node_m = treeasy.node

local function open_text(n)
  return { "<c:dir>" .. n.name .. "</c>  <a:toggle>[-]</a>" }
end

local function collapsed_text(n)
  return { "<c:dir>" .. n.name .. "</c>  <a:toggle>[+]</a>" }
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

`open_text` and `collapsed_text` are functions that receive the node and return a list of strings. The node carries its own data; the functions read it. If multiple node types share the same display logic, a single pair of functions is enough.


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
```

Never mutate `node.children` directly without going through tree_m — views would not be notified.


TEXT AND TAGS

Text returned by `open_text`/`collapsed_text` may contain inline tags:

```
<c:colorname>text</c>    apply a highlight group registered for the class
<a:areaname>text</a>     define a clickable area
```

Tags may be nested freely. In the `click` handler, `ctx.areas` contains all area names whose range contains the cursor position. This is the mechanism for implementing buttons inside labels.

```lua
node.open_text = function(n)
  return {
    "<c:dir>" .. n.name .. "</c>"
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

For "reveal in tree" from an editor buffer, use `goto_node`. It opens all ancestors, schedules a render, and scrolls to the node in a post-render callback.

```lua
view:goto_node(my_node)
```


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

All renders are debounced — multiple modifications in the same tick produce a single render. This is intentional and costs nothing.

To debug the tree structure: run `:TreeInspect` in the view's buffer to open a split with the full tree table (circular references are detected and shown as `<circular ref>`).
