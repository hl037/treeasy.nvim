-- treeasy.view — rendering engine and event dispatcher
local View = {}
View.__index = View

local NS        = vim.api.nvim_create_namespace("treeasy")
local NS_CURSOR = vim.api.nvim_create_namespace("treeasy_cursor")
local uv        = vim.uv or vim.loop

-- ─── Default symbols ─────────────────────────────────────────────────────────

View.DEFAULT_SYMBOLS = {
  mid   = "├─ ",
  last  = "└─ ",
  vert  = "│  ",
  space = "   ",
}

function View.pad_symbols(syms)
  local max_len = 0
  for _, v in pairs(syms) do
    if #v > max_len then max_len = #v end
  end
  local out = {}
  for k, v in pairs(syms) do
    out[k] = v .. string.rep(" ", max_len - #v)
  end
  return out
end

function View.resolve_symbols(user_syms)
  if not user_syms then return View.DEFAULT_SYMBOLS end
  local merged = {}
  for k, v in pairs(View.DEFAULT_SYMBOLS) do
    merged[k] = user_syms[k] or v
  end
  return View.pad_symbols(merged)
end

-- ─── Constructor ─────────────────────────────────────────────────────────────

---@param bufnr        integer
---@param winid        integer
---@param tree         table
---@param root_node    table
---@param symbols      table|nil
---@param sym_groups   table|nil
---@param color_groups table|nil
---@return table View
function View.new(bufnr, winid, tree, root_node, symbols, sym_groups, color_groups)
  local view = setmetatable({
    buffer       = bufnr,
    window       = winid,
    tree         = tree,
    root         = root_node,
    open         = {},
    _line_map    = {},
    _area_map    = {},
    _state       = {},   -- node -> { open_parsed, collapsed_parsed }
    _render_cbs  = {},   -- callbacks drained at end of each _render
    dirty        = false,
    detached     = false,
    symbols      = symbols      or View.DEFAULT_SYMBOLS,
    sym_groups   = sym_groups   or {},
    color_groups = color_groups or {},
    filter       = nil,  -- fn(node, view) -> boolean, see set_filter
  }, View)
  View._by_buffer[bufnr] = view
  return view
end

-- ─── Dirty / schedule ────────────────────────────────────────────────────────

-- Minimum delay (ms) between a modification and the render it triggers.
View.RENDER_DELAY = 20

-- Schedule a render if one is not already pending. The render runs after
-- max(RENDER_DELAY, 3 × duration of the previous render), so modifications
-- arriving in the meantime share the same render. dispatch() renders
-- immediately through flush().
function View:schedule_render(cb)
  if self.detached then return end
  if cb then
    self._render_cbs[#self._render_cbs + 1] = cb
  end
  if self.dirty then return end
  self.dirty = true
  if not self._timer then self._timer = uv.new_timer() end
  local delay = math.max(View.RENDER_DELAY, math.floor(3 * (self._render_cost or 0)))
  self._timer:start(delay, 0, vim.schedule_wrap(function()
    if self.dirty then self:_render() end
  end))
end

-- Render now if a render is pending.
function View:flush()
  if self.dirty then self:_render() end
end

-- Release the render timer. Called when the view is detached.
function View:_close_timer()
  if self._timer then
    self._timer:stop()
    if not self._timer:is_closing() then self._timer:close() end
    self._timer = nil
  end
end

-- ─── Parse cache ─────────────────────────────────────────────────────────────

-- Invalidate the parse cache for a single node (both states).
-- Called by on_update_node. Does not recurse — structure is unchanged.
function View:_invalidate_node(node)
  local s = self._state[node]
  if s then
    s.open_parsed      = nil
    s.collapsed_parsed = nil
  end
end

-- Recursively remove a node and its subtree from _state and open.
-- Called by on_replace_node for the removed subtree.
local function purge_node(state, open, node)
  state[node] = nil
  open[node]  = nil
  if node.children then
    for _, child in ipairs(node.children) do
      purge_node(state, open, child)
    end
  end
end

-- Drop _state and open entries of nodes that are no longer part of the tree:
-- a node is kept when it is reachable through children lists from the tree
-- root or from the view root.
function View:prune_state()
  local reachable = {}
  local function mark(node)
    if reachable[node] then return end
    reachable[node] = true
    if node.children then
      for _, child in ipairs(node.children) do mark(child) end
    end
  end
  if self.tree and self.tree.root then mark(self.tree.root) end
  if self.root then mark(self.root) end
  for node in pairs(self._state) do
    if not reachable[node] then self._state[node] = nil end
  end
  for node in pairs(self.open) do
    if not reachable[node] then self.open[node] = nil end
  end
end

-- ─── Cursor highlight ────────────────────────────────────────────────────────

function View:update_cursor_hl()
  if not vim.api.nvim_buf_is_valid(self.buffer) then return end
  vim.api.nvim_buf_clear_namespace(self.buffer, NS_CURSOR, 0, -1)
  if not vim.api.nvim_win_is_valid(self.window) then return end
  if vim.api.nvim_win_get_buf(self.window) ~= self.buffer then return end
  local line_0 = vim.api.nvim_win_get_cursor(self.window)[1] - 1
  vim.api.nvim_buf_set_extmark(self.buffer, NS_CURSOR, line_0, 0, {
    end_row  = line_0 + 1,
    end_col  = 0,
    hl_group = "TreeasyCursorLine",
    hl_eol   = true,
    hl_mode  = "combine",
    priority = 90,
  })
end

-- ─── Window helpers ──────────────────────────────────────────────────────────

function View:_save_view()
  if not vim.api.nvim_win_is_valid(self.window) then return nil end
  return vim.api.nvim_win_call(self.window, vim.fn.winsaveview)
end

function View:_restore_view(saved)
  if not saved or not vim.api.nvim_win_is_valid(self.window) then return end
  vim.api.nvim_win_call(self.window, function() vim.fn.winrestview(saved) end)
end

-- ─── Tag parsing ─────────────────────────────────────────────────────────────

-- Returns { text, colors={{cs,ce,name,depth},...}, areas={{cs,ce,name,depth},...},
-- indent_col }. Positions are 0-based byte offsets within the clean string.
-- indent_col is the position of the first <indent> tag (0 without one).
local function parse_line(txt)
  local parts  = {}
  local colors = {}
  local areas  = {}
  local clen   = 0
  local cursor = 1
  local stack  = {}
  local indent_col

  while cursor <= #txt do
    local open_s, open_e, ok, on = txt:find("<([ca]):([^>]+)>", cursor)
    local clos_s, clos_e, ck     = txt:find("</([ca])>",        cursor)
    local ind_s, ind_e           = txt:find("<indent>",         cursor, true)

    local do_indent = ind_s and (not open_s or ind_s < open_s) and (not clos_s or ind_s < clos_s)
    local do_open = not do_indent and open_s and (not clos_s or open_s < clos_s)

    if do_indent then
      local before = txt:sub(cursor, ind_s - 1)
      if #before > 0 then parts[#parts + 1] = before; clen = clen + #before end
      indent_col = indent_col or clen
      cursor = ind_e + 1

    elseif do_open then
      local before = txt:sub(cursor, open_s - 1)
      if #before > 0 then parts[#parts + 1] = before; clen = clen + #before end
      stack[#stack + 1] = { kind = ok, name = on, start_col = clen, depth = #stack + 1 }
      cursor = open_e + 1

    elseif clos_s then
      local before = txt:sub(cursor, clos_s - 1)
      if #before > 0 then parts[#parts + 1] = before; clen = clen + #before end
      for i = #stack, 1, -1 do
        if stack[i].kind == ck then
          local entry = table.remove(stack, i)
          if ck == "c" then
            colors[#colors + 1] = { entry.start_col, clen, entry.name, entry.depth }
          else
            areas[#areas + 1]   = { entry.start_col, clen, entry.name, entry.depth }
          end
          break
        end
      end
      cursor = clos_e + 1

    else
      parts[#parts + 1] = txt:sub(cursor)
      break
    end
  end

  return { text = table.concat(parts), colors = colors, areas = areas, indent_col = indent_col or 0 }
end

-- Parse all lines of a raw text list. Returns a list of parse_line results.
local function parse_text(raw_lines)
  local parsed = {}
  for i, raw in ipairs(raw_lines) do
    parsed[i] = parse_line(raw)
  end
  return parsed
end

-- ─── Text resolution ─────────────────────────────────────────────────────────

function View:resolve_text(node, is_open)
  local key = is_open and "open_text" or "collapsed_text"
  if type(node[key]) == "function" then
    local r = node[key](node, self)
    if r ~= nil then return r end
  end
  if type(self.tree[key]) == "function" then
    local r = self.tree[key](node, self)
    if r ~= nil then return r end
  end
  if node.text and #node.text > 0 then return node.text end
  return { "" }
end

-- Raw (unparsed) text of node, as returned by its text functions.
function View:raw_text(node, is_open)
  return self:resolve_text(node, is_open)
end

-- Return cached parsed lines for node, parsing and caching if needed.
function View:_get_parsed(node, is_open)
  local s = self._state[node]
  if not s then
    s = {}
    self._state[node] = s
  end
  local key = is_open and "open_parsed" or "collapsed_parsed"
  if s[key] == nil then
    local raw = self:resolve_text(node, is_open)
    s[key] = parse_text(raw)
  end
  return s[key]
end

-- ─── Prefix segment helpers ──────────────────────────────────────────────────

local function segs_str(segs)
  local parts = {}
  for _, s in ipairs(segs) do parts[#parts + 1] = s.str end
  return table.concat(parts)
end

local function segs_append(segs, type, str)
  local out = {}
  for _, s in ipairs(segs) do out[#out + 1] = s end
  out[#out + 1] = { type = type, str = str }
  return out
end

-- ─── Highlighting ────────────────────────────────────────────────────────────
--
-- Highlights are not stored in the buffer: a decoration provider sets
-- ephemeral extmarks on the lines being drawn, from the segments and parsed
-- colors recorded in _line_map by the last render.

View._by_buffer = {}   -- bufnr -> View

local function hl(bufnr, row, cs, ce, group, priority)
  vim.api.nvim_buf_set_extmark(bufnr, NS, row, cs, {
    end_col   = ce,
    hl_group  = group,
    hl_mode   = "combine",
    priority  = priority,
    ephemeral = true,
    strict    = false,
  })
end

function View:_decorate_line(row)
  local e = self._line_map[row + 1]
  if not e then return end
  local ic, off = e.parsed.indent_col, e.col_offset
  local col = ic
  for _, s in ipairs(e.segs) do
    local group = self.sym_groups[s.type]
    if group then hl(self.buffer, row, col, col + #s.str, group, 200) end
    col = col + #s.str
  end
  for _, c in ipairs(e.parsed.colors) do
    local group = self.color_groups[c[3]]
    if group then
      local cs = c[1] < ic and c[1] or c[1] + off
      local ce = c[2] <= ic and c[2] or c[2] + off
      hl(self.buffer, row, cs, ce, group, 200 + c[4])
    end
  end
end

vim.api.nvim_set_decoration_provider(NS, {
  on_win = function(_, _, bufnr)
    local view = View._by_buffer[bufnr]
    return view ~= nil and not view.detached
  end,
  on_line = function(_, _, bufnr, row)
    local view = View._by_buffer[bufnr]
    if view then view:_decorate_line(row) end
  end,
})

-- ─── Filter ──────────────────────────────────────────────────────────────────

---Set the node filter of the view: nodes for which fn(node, view) returns
---false are not displayed, nor their subtree. The view root is always
---displayed. nil removes the filter. Calling it again with the same function
---re-applies the filter.
---@param fn fun(node: table, view: table): boolean|nil
function View:set_filter(fn)
  self.filter = fn
  self:schedule_render()
end

-- Children of node displayed by the view.
function View:_shown_children(node)
  local children = node.children
  if not children or not self.filter then return children end
  local out = {}
  for _, child in ipairs(children) do
    if self.filter(child, self) then out[#out + 1] = child end
  end
  return out
end

-- ─── Rendering ───────────────────────────────────────────────────────────────

function View:_render()
  -- Always clear dirty first so any modification during render is re-scheduled.
  self.dirty = false
  if self._timer then self._timer:stop() end
  if self.detached or not vim.api.nvim_buf_is_valid(self.buffer) then
    self._render_cbs = {}
    return
  end
  local started = uv.hrtime()

  local lines    = {}
  local line_map = {}
  local area_map = {}
  local sym      = self.symbols

  local function render_node(node, parent_segs, is_last, depth)
    if node.ghost then
      local children = self:_shown_children(node)
      if children and #children > 0 then
        local n = #children
        for i, child in ipairs(children) do
          render_node(child, parent_segs, i == n, depth)
        end
      end
      return
    end

    local conn_seg, add_seg
    if depth > 0 then
      if is_last then
        conn_seg = { type = "last",  str = sym.last }
        add_seg  = { type = "space", str = sym.space }
      else
        conn_seg = { type = "mid",  str = sym.mid }
        add_seg  = { type = "vert", str = sym.vert }
      end
    end

    local first_segs = conn_seg and segs_append(parent_segs, conn_seg.type, conn_seg.str) or parent_segs
    local cont_segs  = add_seg  and segs_append(parent_segs, add_seg.type,  add_seg.str)  or parent_segs

    local str_first  = segs_str(first_segs)
    local str_cont   = segs_str(cont_segs)
    local is_open    = self.open[node] == true

    -- Use cache: only re-parse when the relevant cache slot is nil.
    local parsed_lines = self:_get_parsed(node, is_open)

    for i, parsed in ipairs(parsed_lines) do
      local first   = (i == 1)
      local line_nr = #lines + 1

      if #parsed.areas > 0 then
        area_map[line_nr] = parsed.areas
      end

      local ic = parsed.indent_col
      lines[line_nr]    = parsed.text:sub(1, ic) .. (first and str_first or str_cont)
        .. parsed.text:sub(ic + 1) .. " "
      line_map[line_nr] = {
        node       = node,
        local_line = i,
        col_offset = first and #str_first or #str_cont,
        segs       = first and first_segs or cont_segs,
        parsed     = parsed,
      }
    end

    if is_open then
      local children = self:_shown_children(node)
      if children and #children > 0 then
        local n = #children
        for i, child in ipairs(children) do
          render_node(child, cont_segs, i == n, depth + 1)
        end
      end
    end
  end

  if self.root then render_node(self.root, {}, true, 0) end

  lines[#lines + 1] = ""

  local saved = self:_save_view()

  vim.bo[self.buffer].modifiable = true
  vim.api.nvim_buf_set_lines(self.buffer, 0, -1, false, lines)
  vim.bo[self.buffer].modifiable = false

  self._line_map = line_map
  self._area_map = area_map
  self:_restore_view(saved)
  self:update_cursor_hl()
  self._render_cost = (uv.hrtime() - started) / 1e6

  -- Drain post-render callbacks.
  local cbs = self._render_cbs
  self._render_cbs = {}
  for _, cb in ipairs(cbs) do cb(self) end
end

-- ─── Visibility ──────────────────────────────────────────────────────────────

function View:is_node_visible(node)
  if node == self.root then return true end
  if node.parent == nil then return false end
  if self.filter and not self.filter(node, self) then return false end
  if not (node.parent.ghost or self.open[node.parent]) then return false end
  return self:is_node_visible(node.parent)
end

-- ─── set_open / set_root ─────────────────────────────────────────────────────

---@param node    table
---@param is_open boolean
function View:set_open(node, is_open)
  if node.ghost then return end
  local was_open = self.open[node] == true
  if is_open == was_open then return end

  local ctx = { label_pos = { line_index = 1, col_index = 0 }, view_pos = nil, areas = {} }
  if is_open then
    if node.handler and node.handler["open"] then
      node.handler["open"](node, self, ctx)
    end
    self.open[node] = true
  else
    self.open[node] = false
    if node.handler and node.handler["collapse"] then
      node.handler["collapse"](node, self, ctx)
    end
  end
  self:schedule_render()
end

---@param node table
function View:set_root(node)
  if node ~= self.root then
    self.root = node
    self:prune_state()
  end
  self:schedule_render()
end

-- ─── Core event handler ──────────────────────────────────────────────────────

function View:_handle_event(event, node, ctx)
  if event == "open" then
    if not node.ghost and not self.open[node] then
      if node.handler and node.handler["open"] then
        node.handler["open"](node, self, ctx)
      end
      self.open[node] = true
      self:schedule_render()
    end

  elseif event == "collapse" then
    if not node.ghost and self.open[node] then
      self.open[node] = false
      if node.handler and node.handler["collapse"] then
        node.handler["collapse"](node, self, ctx)
      end
      self:schedule_render()
    end

  elseif event == "toggle_collapse" then
    if not node.ghost then
      if self.open[node] then
        self:_handle_event("collapse", node, ctx)
      else
        self:_handle_event("open", node, ctx)
      end
    end

  else
    if node.handler and node.handler[event] then
      node.handler[event](node, self, ctx)
    end
  end
end

-- ─── dispatch / send_event ───────────────────────────────────────────────────

---@param event        string
---@param win_override integer|nil
function View:dispatch(event, win_override)
  local winid = win_override or self.window

  local line_nr, col, row, wcol
  vim.api.nvim_win_call(winid, function()
    local cursor = vim.api.nvim_win_get_cursor(0)
    line_nr = cursor[1]
    col     = cursor[2]
    row     = vim.fn.winline()
    wcol    = vim.fn.wincol()
  end)

  local entry = self._line_map[line_nr]
  if not entry then return end

  local text_len = #vim.api.nvim_buf_get_lines(self.buffer, line_nr - 1, line_nr, false)[1] - 1
  local ic       = entry.parsed.indent_col
  local col_index
  if col >= text_len then
    col_index = -2
  elseif col < ic then
    col_index = col
  elseif col < ic + entry.col_offset then
    col_index = -1
  else
    col_index = col - entry.col_offset
  end

  local label_pos = { line_index = entry.local_line, col_index = col_index }
  local view_pos  = { win = winid, row = row, col = wcol, bufnr = self.buffer }

  local areas     = {}
  local raw_areas = self._area_map[line_nr]
  if raw_areas and col_index >= 0 then
    for _, a in ipairs(raw_areas) do
      if col_index >= a[1] and col_index < a[2] then
        areas[#areas + 1] = a[3]
      end
    end
  end

  self:_handle_event(event, entry.node, { label_pos = label_pos, view_pos = view_pos, areas = areas })
  self:flush()
end

---@param event string
---@param opts  table  bare node or { node, label_pos? }
function View:send_event(event, opts)
  local node, label_pos
  if opts.internal ~= nil then
    node      = opts
    label_pos = { line_index = 1, col_index = 0 }
  else
    node      = opts.node
    label_pos = opts.label_pos or { line_index = 1, col_index = 0 }
  end

  local view_pos = nil
  for i, e in ipairs(self._line_map) do
    if e.node == node and e.local_line == 1 then
      view_pos = { win = self.window, row = i, col = 1, bufnr = self.buffer }
      break
    end
  end

  self:_handle_event(event, node, { label_pos = label_pos, view_pos = view_pos, areas = {} })
end

-- ─── goto_node ───────────────────────────────────────────────────────────────

---Open all ancestors of node, then move the cursor to it once rendered.
---With opts.center (default true), the line is centered in the window.
---@param node table
---@param opts { center: boolean|nil }|nil
function View:goto_node(node, opts)
  local center = not (opts and opts.center == false)
  local ctx = { label_pos = { line_index = 1, col_index = 0 }, view_pos = nil, areas = {} }

  local cur = node.parent
  while cur ~= nil do
    if not cur.ghost and not self.open[cur] then
      if cur.handler and cur.handler["open"] then
        cur.handler["open"](cur, self, ctx)
      end
      self.open[cur] = true
    end
    if cur == self.root then break end
    cur = cur.parent
  end

  self:schedule_render(function(view)
    for i, e in ipairs(view._line_map) do
      if e.node == node and e.local_line == 1 then
        if vim.api.nvim_win_is_valid(view.window) then
          vim.api.nvim_win_set_cursor(view.window, { i, 0 })
          if center then
            vim.api.nvim_win_call(view.window, function() vim.cmd("normal! zz") end)
          end
          view:update_cursor_hl()
        end
        break
      end
    end
  end)
end

-- ─── Tree-operation callbacks (debounced) ────────────────────────────────────

-- New node has no state — first render will parse it.
function View:on_insert_node(_node)
  self:schedule_render()
end

-- Invalidate parse cache for node (structure unchanged, text changed).
function View:on_update_node(node)
  self:_invalidate_node(node)
  self:schedule_render()
end

-- Purge removed subtree from state and open map. Schedule re-render.
-- When old is the view root, the view follows the replacement.
function View:on_replace_node(old, new_node)
  purge_node(self._state, self.open, old)
  if old == self.root then self.root = new_node end
  self:schedule_render()
end

-- Purge the subtrees of the removed children. Schedule re-render.
function View:on_set_children(_node, removed)
  for _, child in ipairs(removed) do
    purge_node(self._state, self.open, child)
  end
  self:schedule_render()
end

-- Purge the subtrees of the removed nodes and the parse cache of the changed
-- ones. Schedule re-render.
function View:on_reconcile(_node, removed, changed)
  for _, n in ipairs(removed) do
    purge_node(self._state, self.open, n)
  end
  for _, n in ipairs(changed) do
    self:_invalidate_node(n)
  end
  self:schedule_render()
end

-- ─── Snapshot / restore ──────────────────────────────────────────────────────
--
-- A snapshot is a plain table (strings, numbers, booleans and tables only) that
-- can be serialized, e.g. with vim.json.encode. Nodes are identified by the
-- chain of keys from the tree root, as returned by opts.key(node). The default
-- key is node.key when set, otherwise the node index among its siblings.
-- Nodes whose key is nil are ignored.
--
-- Format:
--   {
--     version = 1,
--     open    = entry,                -- entry of the tree root
--     root    = { key, ... } | nil,   -- view root (nil: tree root)
--     cursor  = { path = { key, ... }, line = n, col = n, offset = n } | nil,
--   }
--   entry = { o = true|nil, c = { [key] = entry, ... } | nil }

local function default_key(node)
  if node.key ~= nil then return tostring(node.key) end
  return tostring(node.index)
end

local function key_path(node, root, key)
  local path = {}
  local cur  = node
  while cur ~= nil and cur ~= root do
    local k = key(cur)
    if k == nil then return nil end
    table.insert(path, 1, k)
    cur = cur.parent
  end
  if cur ~= root then return nil end
  return path
end

local function child_by_key(node, k, key)
  for _, child in ipairs(node.children or {}) do
    if key(child) == k then return child end
  end
  return nil
end

local function resolve_path(root, path, key)
  local cur = root
  for _, k in ipairs(path) do
    cur = child_by_key(cur, k, key)
    if not cur then return nil end
  end
  return cur
end

---Capture the open state, view root and cursor position.
---Only nodes whose content is displayed (open or ghost) are traversed.
---@param opts { key: fun(node): string|nil }|nil
---@return table snapshot
function View:snapshot(opts)
  local key  = (opts and opts.key) or default_key
  local root = self.tree and self.tree.root
  local snap = { version = 1 }
  if not root then return snap end

  local function capture(node)
    local entry = {}
    if not node.ghost and self.open[node] then entry.o = true end
    if node.children and (node.ghost or entry.o) then
      for _, child in ipairs(node.children) do
        local k = key(child)
        if k ~= nil then
          local sub = capture(child)
          if sub then
            entry.c = entry.c or {}
            if entry.c[k] == nil then entry.c[k] = sub end
          end
        end
      end
    end
    if entry.o or entry.c then return entry end
    return nil
  end
  snap.open = capture(root) or {}

  if self.root and self.root ~= root then
    snap.root = key_path(self.root, root, key)
  end

  if vim.api.nvim_win_is_valid(self.window)
  and vim.api.nvim_win_get_buf(self.window) == self.buffer then
    local cursor = vim.api.nvim_win_get_cursor(self.window)
    local e      = self._line_map[cursor[1]]
    if e then
      local path = key_path(e.node, root, key)
      if path then
        local topline = vim.api.nvim_win_call(self.window, function()
          return vim.fn.line("w0")
        end)
        snap.cursor = {
          path   = path,
          line   = e.local_line,
          col    = cursor[2],
          offset = cursor[1] - topline,
        }
      end
    end
  end

  return snap
end

---Apply a snapshot taken with View:snapshot. Nodes are opened top-down through
---set_open, so children loaded synchronously by an open handler are restored
---too; children loaded asynchronously can be restored by calling restore
---again once they are available. Open nodes absent from the snapshot are
---collapsed. Nodes missing from the tree, nodes with a nil key and siblings
---sharing an already used key are left as they are.
---@param snap table
---@param opts { key: fun(node): string|nil }|nil
function View:restore(snap, opts)
  if type(snap) ~= "table" or snap.version ~= 1 then return end
  local key  = (opts and opts.key) or default_key
  local root = self.tree and self.tree.root
  if not root then return end

  local function apply(node, entry)
    if not node.ghost then self:set_open(node, entry ~= nil and entry.o == true) end
    if not (node.ghost or self.open[node]) or not node.children then return end
    local subs = entry and entry.c or {}
    local seen = {}
    for _, child in ipairs(node.children) do
      local k = key(child)
      if k ~= nil and not seen[k] then
        seen[k] = true
        apply(child, subs[k])
      end
    end
  end
  apply(root, snap.open or {})

  if snap.root then
    local node = resolve_path(root, snap.root, key)
    if node then self:set_root(node) end
  else
    self:set_root(root)
  end

  local cursor = snap.cursor
  self:schedule_render(function(view)
    if not cursor or not vim.api.nvim_win_is_valid(view.window) then return end
    local node = resolve_path(root, cursor.path, key)
    if not node then return end
    for i, e in ipairs(view._line_map) do
      if e.node == node and e.local_line == (cursor.line or 1) then
        vim.api.nvim_win_set_cursor(view.window, { i, cursor.col or 0 })
        vim.api.nvim_win_call(view.window, function()
          vim.fn.winrestview({ topline = math.max(1, i - (cursor.offset or 0)) })
        end)
        break
      end
    end
  end)
end

return View
