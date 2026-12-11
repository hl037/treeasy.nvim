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
- Mouse support via `<LeftRelease>` (ignored when the mouse is not over a text line of the tree window)
- Debounced rendering with per-node parse cache
- `goto_node` for programmatic scroll-to
- Serializable snapshot / restore of the view state (open nodes, view root, cursor), e.g. for `:mksession`
- `:TreeInspect` buffer command for debugging

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):
```lua
{ "hl037/treeasy.nvim" }
```

Using [packer.nvim](https://github.com/wbthomason/packer.nvim):
```lua
use "hl037/treeasy.nvim"
```

Using [vim-plug](https://github.com/junegunn/vim-plug):
```vim
Plug 'hl037/treeasy.nvim'
```

## Quick start

```lua
local treeasy = require("treeasy")
local tree_m  = treeasy.tree
local node_m  = treeasy.node

-- Always check before setting so user config is not overwritten.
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
  })
end

local function open_text(n)
  return { "<c:dir>" .. n.label .. "</c>  <a:toggle>[-]</a>" }
end
local function collapsed_text(n)
  return { "<c:dir>" .. n.label .. "</c>  <a:toggle>[+]</a>" }
end

local function on_open(node, view, ctx)
  if node.children ~= nil then return end
  node.children = {}
  -- populate node.children here (lazy loading)
end

local function on_click(node, view, ctx)
  for _, area in ipairs(ctx.areas) do
    if area == "toggle" then
      view:_handle_event("toggle_collapse", node, ctx)
    end
  end
end

local root = node_m.new()
root.label          = "src/"
root.open_text      = open_text
root.collapsed_text = collapsed_text
root.handler["open"]  = on_open
root.handler["click"] = on_click

local t = tree_m.new({ class = "myclass", root = root })

vim.cmd("topleft 35vsplit")
local view = treeasy.attach_tree(vim.api.nvim_get_current_win(), t)
view:set_open(root, true)
```

## Architecture

```
treeasy/
├── init.lua    public API: attach_tree, set_keymap, set_colors, set_symbols
├── tree.lua    tree manipulation: replace_node, insert_node, set_children, reconcile, update_node
├── node.lua    node constructor, default open_rec/collapse_rec handlers
└── view.lua    rendering engine, tag parser, event dispatch
```

### Tree / node lifecycle

A **tree** owns a root node and a list of views. When `tree.replace_node`, `tree.insert_node`, `tree.set_children` or `tree.update_node` is called, all attached views are notified and schedule a debounced re-render automatically. A view is detached from its tree when its buffer is wiped out.

A **node** is a plain Lua table. The engine reads `text`, `children`, `parent`, `index`, `ghost`, `open_text`, `collapsed_text`, `handler` and `internal`. Everything else is userdata — add whatever fields you need.

A node can be freely mutated before it is added to the tree. Once part of a live tree, all structural changes must go through `tree_m.*` so views are notified. The one exception is lazy loading inside an `open` handler — see below.

Node validity:
- Valid non-root: `node.parent ~= nil`
- Valid root: `node.parent == nil` and `node.tree ~= nil`
- Invalid (detached): `node.parent == nil` and `node.tree == nil`

### Lazy loading

Set `node.children = nil` initially. Populate in the `open` handler — it fires before re-render, so children will be picked up automatically. The `children == nil` guard is important: it ensures the node has not been opened by another view already.

```lua
node.handler["open"] = function(n, view, ctx)
  if n.children ~= nil then return end
  n.children = {}
  for i, item in ipairs(fetch(n)) do
    local child = node_m.new({ parent = n, index = i })
    child.handler["open"] = on_open
    n.children[i] = child
  end
end
```

This direct mutation of `node.children` is a narrow exception — outside of this lazy-loading pattern, always use `tree_m.insert_node` / `tree_m.replace_node` / `tree_m.set_children`.

To reload the children of an already loaded node, build the new list (reusing the existing child tables that are still present) and call `tree_m.set_children(node, children)`: reused children keep their open state, removed ones are purged from the views.

When the children come from data (LSP symbols, directory entries…), `tree_m.reconcile` does this matching itself: it takes a list of specs, matches them with the existing children by key, reuses the matching nodes, creates the missing ones and releases the removed ones, recursively through `spec.children`.

```lua
tree_m.reconcile(node, specs, {
  key    = function(spec) return spec.kind .. ":" .. spec.name end,
  create = function(spec, parent) return make_node(spec) end,
  update = function(n, spec) n.range = spec.range; return false end,
  delete = function(n) release(n) end,
})
```

### Ghost nodes

A node with `ghost = true` is never rendered. Its children appear at the same depth without any connector symbol — useful for multi-root layouts (header + tree root as siblings):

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
1. `node.open_text(node, view)` / `node.collapsed_text(node, view)`
2. `tree.open_text(node, view)` / `tree.collapsed_text(node, view)`
3. `node.text`
4. `{ "" }`

### Inline tags

```
<c:colorname>text</c>    apply a named color
<a:areaname>text</a>     define a clickable area
<indent>                 place the tree prefix here
```

Tags may be nested. Inner `<c:>` tags get higher extmark priority. All `<a:>` tags matching the cursor position are collected in `ctx.areas`.

The tree prefix (indentation and symbols) goes at the first `<indent>` tag of the line, at its start without one: the text before the tag stays in a column at the left of the tree. Text of the same width before the tag keeps the columns aligned.

### Rendering

All renders are deferred — `view:schedule_render()` batches the modifications arriving within max(`View.RENDER_DELAY` = 20 ms, 3 × the duration of the previous render) into a single render. `view:flush()` renders a pending render immediately; `view:dispatch()` calls it, so user actions are not delayed. `view:_render()` is private and must never be called directly. Parse results are cached per node; `tree_m.update_node` invalidates the cache.

Highlights are not stored in the buffer: a decoration provider sets ephemeral extmarks on the lines being drawn, so a render only writes text.

### Filtering

```lua
view:set_filter(function(node, view) return not node.hidden end)
```

Rejected nodes are not displayed, nor their subtree; tree symbols follow the displayed siblings. Call `set_filter` again with the same function after a change of the data it reads.

`view:schedule_render(cb)` accepts an optional callback executed after the render, with the view as argument. Used internally by `goto_node`.

### Navigating to a node

```lua
view:goto_node(node)                      -- opens all ancestors, then scrolls to the node
view:goto_node(node, { center = false })  -- same, without centering the line
```

### Saving and restoring the view state

```lua
local snap = view:snapshot({ key = function(node) return node.id end })
-- snap is a plain table: vim.json.encode(snap) can be stored in a session
view:restore(snap, { key = function(node) return node.id end })
```

Nodes are matched by the chain of keys from the tree root (default key: `node.key`, otherwise the sibling index). `restore` opens nodes top-down through their `open` handlers, so lazily loaded children are restored too.

`view:set_root(node)` keeps the state of every node still in the tree; the state of nodes removed from the tree is dropped (`view:prune_state()` does the same on demand).

### Debugging

Run `:TreeInspect` in the view buffer to dump the full tree structure into a scratch split. Circular references (`parent`, `tree`) are shown as `<circular ref>`.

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
