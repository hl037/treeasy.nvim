# treeasy.nvim

A minimal tree-view engine for Neovim. Handles rendering, expand/collapse, keyboard and mouse events, inline color and area tags. Does not provide any backend — file system, LSP symbols, DAP, etc. are implemented by the caller.

## Features

- Multi-line nodes
- Lazy children (populate on first open)
- Ghost nodes (invisible containers for multi-root layouts)
- Inline `<c:name>` color tags and `<a:name>` clickable area tags, with nesting
- Per-class keymaps, symbols and colors — hot-patched on live views
- Per-symbol highlight groups for tree prefix characters
- Cursor line via extmarks (colors always visible on top)
- Multiple views on the same tree with independent open state
- Mouse support via `<LeftRelease>`

## Installation

With lazy.nvim:
```lua
{ dir = "/path/to/treeasy.nvim" }
```

## Quick start

```lua
local treeasy = require("treeasy")
local tree_m  = treeasy.tree
local node_m  = treeasy.node

treeasy.set_colors("myclass", {
  dir  = "#7aa2f7",
  leaf = "#9ece6a",
})

treeasy.set_keymap("myclass", {
  toggle_collapse = { "<CR>", "<2-LeftMouse>" },
  click           = { "<LeftRelease>" },
})

local root = node_m.new()
root.label          = "src/"
root.open_text      = function(n) return { "<c:dir>" .. n.label .. "</c> [-]" } end
root.collapsed_text = function(n) return { "<c:dir>" .. n.label .. "</c> [+]" } end
root.handler["open"] = function(node, view, ctx)
  if node.children then return end
  node.children = { ... }
end
root.handler["click"] = function(node, view, ctx)
  for _, area in ipairs(ctx.areas) do
    if area == "toggle" then
      view:_handle_event("toggle_collapse", node, ctx)
    end
  end
end

local t = tree_m.new({ class = "myclass", root = root })

vim.cmd("topleft 35vsplit")
local view = treeasy.attach_tree(vim.api.nvim_get_current_win(), t)
view:set_open(root, true)
```

## Architecture

```
treeasy/
├── init.lua    public API: attach_tree, set_keymap, set_colors, set_symbols
├── tree.lua    tree manipulation: replace_node, insert_node, update_node
├── node.lua    node constructor, default open_rec/collapse_rec handlers
└── view.lua    rendering engine, tag parser, event dispatch
```

### Tree / node lifecycle

A **tree** owns a root node and a list of views. When `tree.replace_node`, `tree.insert_node` or `tree.update_node` is called, all attached views are notified and re-render automatically.

A **node** is a plain Lua table. The engine reads `text`, `children`, `parent`, `index`, `ghost`, `open_text`, `collapsed_text`, `handler` and `internal`. Everything else is userdata — add whatever fields you need.

Node validity:
- Valid non-root: `node.parent ~= nil`
- Valid root: `node.parent == nil` and `node.tree ~= nil`
- Invalid (detached): `node.parent == nil` and `node.tree == nil`

### Ghost nodes

A node with `ghost = true` is never rendered. Its children appear at the same indentation depth as the ghost itself. Use this to build multi-root trees:

```lua
local ghost  = node_m.new(); ghost.ghost = true
local header = node_m.new({ text = { "My Tree" } })
local root   = node_m.new({ ... })
ghost.children = { header, root }
header.parent = ghost; header.index = 1
root.parent   = ghost; root.index   = 2
local t = tree_m.new({ class = "myclass", root = ghost })
```

### Text resolution

For each node, displayed text is resolved in order:
1. `node.open_text(node)` / `node.collapsed_text(node)`
2. `tree.open_text(node)` / `tree.collapsed_text(node)`
3. `node.text`
4. `{ "" }`

The first function that returns a non-nil value wins. This lets you define a single set of text functions at the tree level and override per node as needed.

### Inline tags

Tags are stripped from the text before display. Their byte ranges (within the stripped text) are used for extmarks and hit-testing.

```
<c:colorname>text</c>    apply a named color
<a:areaname>text</a>     define a clickable area
```

Tags may be nested. Inner `<c:>` tags get higher extmark priority. All `<a:>` tags matching the cursor position are collected in `ctx.areas`.

### Event handlers

```lua
node.handler["myevent"] = function(node, view, ctx)
  -- ctx.label_pos.line_index  1-based line within node.text
  -- ctx.label_pos.col_index   0+ = within label; -1 = on prefix; -2 = after label
  -- ctx.view_pos.win/row/col/bufnr
  -- ctx.areas                 { "areaname", ... }
end
```

Built-in events: `open`, `collapse`, `toggle_collapse`, `open_rec`, `collapse_rec`.

`open_rec` and `collapse_rec` are forwarded to `node.handler` like any custom event — the default handlers implement standard recursion via `view:send_event`, allowing cycle detection or early termination at the handler level.

### Highlight groups

| Group | Default | Description |
|---|---|---|
| `TreeasyCursorLine` | links to `CursorLine` | Cursor line (extmark-based) |
| `treeasy_{class}_{name}` | from `set_colors` | Named label colors |
| `treeasy_{class}_sym_mid` | empty | `├─` symbol |
| `treeasy_{class}_sym_last` | empty | `└─` symbol |
| `treeasy_{class}_sym_vert` | empty | `│` continuation |
| `treeasy_{class}_sym_space` | empty | blank continuation |

## API reference

See `:help treeasy` for the full reference.
