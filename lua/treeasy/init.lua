-- treeasy — public API
local View = require("treeasy.view")

local M = {}

local _keymaps        = {}   -- class -> { event -> { key, ... } }
local _views_by_class = {}   -- class -> { View, ... }
local _symbols        = {}   -- class -> raw user symbols
local _colors         = {}   -- class -> { name -> hl def }

-- ─── Keymap helpers ──────────────────────────────────────────────────────────

local function unbind_km(bufnr, mappings)
  if not mappings then return end
  for _, bindings in pairs(mappings) do
    for _, key in ipairs(bindings) do
      pcall(vim.keymap.del, "n", key, { buffer = bufnr })
      pcall(vim.keymap.del, "i", key, { buffer = bufnr })
    end
  end
end


-- True when key is a mouse key (<LeftRelease>, <2-LeftMouse>, <RightDrag>...).
local function is_mouse_key(key)
  local k = key:lower()
  return k:find("mouse") ~= nil or k:find("release") ~= nil or k:find("drag") ~= nil
end

-- True when the mouse is over a text line of window win. The screen row is
-- compared with the position of the window: getmousepos().winid alone can
-- name the current window for a button released on the tabline.
local function mouse_over(win)
  local m = vim.fn.getmousepos()
  if m.winid ~= win or m.line == 0 then return false end
  local top = vim.fn.win_screenpos(win)[1]
  if top == 0 then return false end
  if vim.wo[win].winbar ~= "" then top = top + 1 end
  return m.screenrow >= top and m.screenrow < top + vim.api.nvim_win_get_height(win)
end

-- Mouse keys dispatch their event only when the mouse is over a text line of
-- the current window: a button released on the tabline (after a tab switch,
-- for instance), a winbar or another window does not act on the tree.
local function bind_km(view, mappings)
  if not mappings then return end
  local bufnr = view.buffer
  for event, bindings in pairs(mappings) do
    for _, key in ipairs(bindings) do
      local mouse = is_mouse_key(key)
      vim.keymap.set({ "n", "i" }, key, function()
        if mouse and not mouse_over(vim.api.nvim_get_current_win()) then return end
        view:dispatch(event)
      end, {
        buffer  = bufnr,
        noremap = true,
        silent  = true,
        nowait  = true,
        desc    = "treeasy:" .. event,
      })
    end
  end
end

-- ─── Color helpers ───────────────────────────────────────────────────────────

local function build_color_groups(class, color_map)
  if not color_map then return {} end
  local groups = {}
  for name, hl in pairs(color_map) do
    local group = "treeasy_" .. class .. "_" .. name
    local def   = type(hl) == "string" and { fg = hl } or vim.deepcopy(hl)
    if def.bg == nil then def.bg = "NONE" end
    vim.api.nvim_set_hl(0, group, def)
    groups[name] = group
  end
  return groups
end

-- ─── Symbol hl helpers ───────────────────────────────────────────────────────

local function build_sym_groups(class)
  local groups = {}
  for _, kind in ipairs({ "mid", "last", "vert", "space" }) do
    local group = "treeasy_" .. class .. "_sym_" .. kind
    -- Create with empty def if not already defined — user can override freely.
    if vim.fn.hlID(group) == 0 then
      vim.api.nvim_set_hl(0, group, {})
    end
    groups[kind] = group
  end
  return groups
end

-- ─── Public API ──────────────────────────────────────────────────────────────

function M.get_symbols(class) return _symbols[class] end

function M.set_symbols(class, syms)
  _symbols[class] = syms
  local resolved = View.resolve_symbols(syms)
  local views    = _views_by_class[class]
  if not views then return end
  for _, view in ipairs(views) do
    view.symbols = resolved
    view:schedule_render()
  end
end

function M.get_keymap(class) return _keymaps[class] end

function M.set_keymap(class, mappings)
  local old = _keymaps[class]
  _keymaps[class] = mappings
  local views = _views_by_class[class]
  if not views then return end
  for _, view in ipairs(views) do
    unbind_km(view.buffer, old)
    bind_km(view, mappings)
  end
end

function M.get_colors(class) return _colors[class] end

function M.set_colors(class, color_map)
  _colors[class] = color_map
  local groups   = build_color_groups(class, color_map)
  local views    = _views_by_class[class]
  if not views then return end
  for _, view in ipairs(views) do
    view.color_groups = groups
    view:schedule_render()
  end
end

---Dump tree structure to a list of lines for debugging.
---If {view} is provided, node entries include view-specific open state and
---raw (pre-strip) open/collapsed text resolved the same way as the renderer.
---@param t    table  tree
---@param view table|nil
---@return string[]
function M.inspect_tree(t, view)
  local lines   = {}
  local visited = {}

  local function dump(val, indent, key)
    local prefix = string.rep("  ", indent) .. (key and tostring(key) .. " = " or "")
    if type(val) == "table" then
      if val.buffer and val.window and val._line_map then
        lines[#lines + 1] = prefix .. "<View buf=" .. tostring(val.buffer) .. " win=" .. tostring(val.window) .. ">"
        return
      end
      if visited[val] then
        lines[#lines + 1] = prefix .. "<circular ref>"
        return
      end
      visited[val] = true
      -- For nodes, annotate with view-specific info when available.
      local node_ann = ""
      if view and val.internal ~= nil then
        local is_open = view.open[val] == true
        local s       = view._state and view._state[val]
        node_ann = " [" .. (is_open and "open" or "closed") .. "]"
        lines[#lines + 1] = prefix .. "{" .. node_ann
        lines[#lines + 1] = string.rep("  ", indent + 1) .. "open_text      = " .. vim.inspect(view:raw_text(val, true))
        lines[#lines + 1] = string.rep("  ", indent + 1) .. "collapsed_text = " .. vim.inspect(view:raw_text(val, false))
        if s then
          lines[#lines + 1] = string.rep("  ", indent + 1) .. "cache = { open=" .. (s.open_parsed and "parsed" or "nil") .. ", collapsed=" .. (s.collapsed_parsed and "parsed" or "nil") .. " }"
        end
      else
        lines[#lines + 1] = prefix .. "{"
      end
      for k, v in pairs(val) do
        if k ~= "internal" then
          dump(v, indent + 1, k)
        end
      end
      lines[#lines + 1] = string.rep("  ", indent) .. "}"
      visited[val] = nil
    elseif type(val) == "function" then
      lines[#lines + 1] = prefix .. "<function>"
    else
      lines[#lines + 1] = prefix .. vim.inspect(val)
    end
  end

  dump(t, 0)
  return lines
end

---Detach view from its tree and from the class registry.
---Called automatically when the view buffer is wiped out.
---@param view table View
function M.detach_view(view)
  if view.detached then return end
  view.detached = true
  view:_close_timer()
  if View._by_buffer[view.buffer] == view then View._by_buffer[view.buffer] = nil end
  local function remove(list)
    if not list then return end
    for i = #list, 1, -1 do
      if list[i] == view then table.remove(list, i) end
    end
  end
  if view.tree then remove(view.tree.views) end
  for _, views in pairs(_views_by_class) do remove(views) end
end

---Attach a tree to a window. Creates and configures a new buffer.
---@param winid integer  target window (0 = current)
---@param t     table    tree created with tree.new()
---@return table View
function M.attach_tree(winid, t)
  if winid == 0 then winid = vim.api.nvim_get_current_win() end

  local bufnr = vim.api.nvim_create_buf(false, true)

  -- Buffer options
  local bo      = vim.bo[bufnr]
  bo.buftype    = "nofile"
  bo.swapfile   = false
  bo.bufhidden  = "wipe"
  bo.modifiable = false
  bo.filetype   = "treeasy"

  -- Window options
  local wo            = vim.wo[winid]
  wo.number           = false
  wo.relativenumber   = false
  wo.wrap             = false
  wo.signcolumn       = "no"
  wo.foldcolumn       = "0"
  wo.scrolloff        = 0
  wo.conceallevel     = 0
  wo.cursorline       = false

  -- Global HL groups (created once; user may override)
  vim.api.nvim_set_hl(0, "TreeasyCursorLine", { link = "CursorLine", default = true })

  vim.api.nvim_win_set_buf(winid, bufnr)

  local class        = t.class
  local symbols      = View.resolve_symbols(_symbols[class])
  local sym_groups   = build_sym_groups(class)
  local color_groups = build_color_groups(class, _colors[class])

  local view = View.new(bufnr, winid, t, t.root, symbols, sym_groups, color_groups)
  t.views[#t.views + 1] = view

  if not _views_by_class[class] then _views_by_class[class] = {} end
  _views_by_class[class][#_views_by_class[class] + 1] = view

  -- Update cursor highlight on every cursor move in this buffer.
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    buffer   = bufnr,
    callback = function() view:update_cursor_hl() end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer   = bufnr,
    once     = true,
    callback = function() M.detach_view(view) end,
  })

  vim.api.nvim_buf_create_user_command(bufnr, "TreeInspect", function()
    local lines  = M.inspect_tree(view.tree, view)
    local ibufnr = vim.api.nvim_create_buf(false, true)
    vim.bo[ibufnr].buftype    = "nofile"
    vim.bo[ibufnr].bufhidden  = "wipe"
    vim.bo[ibufnr].modifiable = true
    vim.api.nvim_buf_set_lines(ibufnr, 0, -1, false, lines)
    vim.bo[ibufnr].modifiable = false
    vim.bo[ibufnr].filetype   = "lua"
    vim.cmd("botright 20split")
    vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), ibufnr)
  end, { desc = "Inspect treeasy tree structure" })

  bind_km(view, _keymaps[class])
  view:schedule_render()
  return view
end

M.tree = require("treeasy.tree")
M.node = require("treeasy.node")
M.View = require("treeasy.view")

return M
