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


local function bind_km(view, mappings)
  if not mappings then return end
  local bufnr = view.buffer
  for event, bindings in pairs(mappings) do
    for _, key in ipairs(bindings) do
      vim.keymap.set({ "n", "i" }, key, function() view:dispatch(event) end, {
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
    view:render()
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
    view:render()
  end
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

  bind_km(view, _keymaps[class])
  view:render()
  return view
end

M.tree = require("treeasy.tree")
M.node = require("treeasy.node")
M.View = require("treeasy.view")

return M
