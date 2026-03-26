treeasy.nvim is a Neovim tree-view engine written in Lua. It handles rendering, expand/collapse, mouse/keyboard events, and inline color/area tags. It does not provide any data backend — that is the responsibility of the plugin built on top of it.

The library is structured around four modules: `treeasy` (public API), `treeasy.tree` (tree manipulation), `treeasy.node` (node constructor), and `treeasy.view` (rendering and event dispatch). All are accessible via `require("treeasy")` which re-exports `treeasy.tree`, `treeasy.node`, and `treeasy.View`.

Configuration (keymaps, colors, symbols) is registered per **class** — a string that identifies a family of trees (e.g. `"filesystem"`, `"symbols"`). Class config applies to all trees and views of that class, and hot-patches live views immediately.


SETUP

```lua
local treeasy = require("treeasy")
local tree_m  = treeasy.tree
local node_m  = treeasy.node

treeasy.set_keymap("myclass", {
  toggle_collapse = { "<CR>", "<2-LeftMouse>" },
  click           = { "<LeftRelease>" },   -- use LeftRelease, not LeftMouse
})

treeasy.set_colors("myclass", {
  dir  = "#7aa2f7",                            -- hex string shorthand
  bold = { fg = "#ffffff", bold = true },       -- full nvim_set_hl dict
})

treeasy.set_symbols("myclass", {               -- partial override ok
  mid = "├── ", last = "└── ",
})
```

`attach_tree(winid, tree)` creates a new buffer, sets all window options (no number/wrap/signcolumn, scrolloff=0, conceallevel=0, cursorline=false) and returns a View.

```lua
vim.cmd("topleft 35vsplit")
local view = treeasy.attach_tree(vim.api.nvim_get_current_win(), t)
```


NODE STRUCTURE

Nodes are plain Lua tables. Engine-owned fields:

- `text`           string[]    displayed lines (fallback)
- `open_text`      fn|nil      fn(node)->string[]  text when open
- `collapsed_text` fn|nil      fn(node)->string[]  text when collapsed
- `handler`        table       event_name -> fn(node, view, ctx)
- `children`       table|nil   child nodes; nil = leaf or not yet loaded
- `parent`         table|nil   parent node; nil for root or invalidated
- `tree`           table|nil   set only on the tree root node
- `index`          integer     1-based position in parent.children
- `ghost`          boolean     if true, node is invisible (see below)
- `internal`       table       reserved for the engine — do not use

All other fields are userdata and can be set freely.

Text resolution order (first non-nil wins):
1. `node.open_text(node)` / `node.collapsed_text(node)`
2. `tree.open_text(node)` / `tree.collapsed_text(node)`
3. `node.text`
4. `{ "" }`

Call `tree_m.update_node(node)` after changing text fields so views re-render.


GHOST NODES

A node with `ghost = true` is never rendered. Its children appear at the same indentation depth as the ghost. Use this for multi-root layouts (header + tree root as siblings):

```lua
local ghost = node_m.new(); ghost.ghost = true
local header = node_m.new({ text = { "My Plugin" } })
local root   = node_m.new()
ghost.children = { header, root }
header.parent = ghost; header.index = 1
root.parent   = ghost; root.index   = 2
local t = tree_m.new({ class = "myclass", root = ghost })
```

Depth-0 nodes (direct children of ghost, or the non-ghost root) are rendered without a connector symbol.


LAZY LOADING

Set `node.children = nil` initially. Populate in the `open` handler, which fires before the view re-renders:

```lua
node.handler["open"] = function(n, view, ctx)
  if n.children ~= nil then return end
  n.children = {}
  for i, item in ipairs(fetch_items(n)) do
    local child = node_m.new({ parent = n, index = i })
    child.handler["open"] = on_open   -- reuse same handler
    n.children[i] = child
  end
end
```


EVENT HANDLERS

All handlers receive `(node, view, ctx)`.

`ctx` fields:
- `ctx.label_pos.line_index`  1-based line within node.text
- `ctx.label_pos.col_index`   byte offset within label (stripped of tags)
  - `>= 0` : within label text
  - `-1`   : cursor is on the tree prefix (├─ │ etc.)
  - `-2`   : cursor is after the label (trailing space)
- `ctx.view_pos`  `{ win, row, col, bufnr }` — nil if node not visible
- `ctx.areas`     list of area names matching cursor position

Built-in events handled by the engine: `open`, `collapse`, `toggle_collapse`.
`open_rec` and `collapse_rec` are forwarded to `node.handler` — default handlers are pre-installed by `node.new()` and implement standard recursion via `view:send_event`. Override to add cycle detection.

Custom events: anything else is forwarded directly to `node.handler[event]`.


INLINE TAGS

Tags are stripped from text before display. Their byte ranges in the stripped text drive extmarks and area hit-testing.

```
<c:colorname>text</c>    color the text range (uses class color groups)
<a:areaname>text</a>     define a clickable area
```

Tags may nest freely. Inner `<c:>` tags get higher extmark priority (200 + nesting depth), so inner colors win over outer ones. All `<a:>` tags containing the cursor are collected in `ctx.areas`.

Example:
```lua
node.open_text = function(n)
  return { "<c:dir>" .. n.name .. "</c>  <a:toggle><c:btn>[-]</c></a>" }
end
```

In the click handler:
```lua
node.handler["click"] = function(node, view, ctx)
  for _, area in ipairs(ctx.areas) do
    if area == "toggle" then
      view:_handle_event("toggle_collapse", node, ctx)
    end
  end
end
```


VIEW API

`view:set_open(node, bool)`      open or collapse a node programmatically
`view:set_root(node)`            change the view root and re-render
`view:dispatch(event [, winid])` dispatch at current cursor (reads via nvim_win_call)
`view:send_event(event, opts)`   dispatch to a specific node; opts = node or {node, label_pos}
`view:is_node_visible(node)`     true if all ancestors are open or ghost
`view:render()`                  force full re-render

`view.open`   table mapping node -> bool (read to check open state)
`view.buffer` buffer number
`view.window` window id


TREE API

`tree_m.new({ class, root })`         create a tree
`tree_m.replace_node(old, new|nil)`   replace or delete a node; invalidates old
`tree_m.insert_node(node)`            insert node at node.index in node.parent.children
`tree_m.update_node(node)`            notify views that node text changed
`tree_m.get_root(node)`               walk up to tree root
`tree_m.is_open(node)`                returns list of { view, is_open, is_visible }

Node validity after replace_node:
- `node.parent = nil` and `node.tree = nil` means invalidated
- `node.parent = nil` and `node.tree ~= nil` means tree root


HIGHLIGHT GROUPS

`TreeasyCursorLine`               cursor line; links to CursorLine by default
`treeasy_{class}_{name}`          label color from set_colors
`treeasy_{class}_sym_mid`         ├─ symbol color
`treeasy_{class}_sym_last`        └─ symbol color
`treeasy_{class}_sym_vert`        │  continuation color
`treeasy_{class}_sym_space`       blank continuation color

Color extmarks use `hl_mode = "combine"` at priority 200+depth, so they always appear above the cursor line extmark (priority 90).


COMMON PATTERNS

Multi-root with header:
  Use a ghost root node containing a header node and one or more real root nodes as siblings.

Buttons in labels:
  Wrap clickable text in `<a:name>` tags. In the click handler, check `ctx.areas` and dispatch accordingly. Bind `<LeftRelease>` (not `<LeftMouse>`) to ensure the cursor is positioned before dispatch.

Recursive expand/collapse:
  Bind `open_rec` / `collapse_rec` events. The default handlers recurse via `send_event` so each node's own handler is called — safe for lazy trees. Override `node.handler["open_rec"]` to add cycle detection.

Programmatic open without focus:
  Use `view:send_event("open", node)` — no cursor required.

Popup positioning:
  Use `ctx.view_pos.win`, `.row`, `.col` with `nvim_open_win` for floating windows anchored to the clicked node.
