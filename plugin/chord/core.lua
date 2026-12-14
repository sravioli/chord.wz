---@module "chord.core"

local Logger = require "chord.logger"
local config = require "chord.config"
local deps = require "chord.deps"
local wezterm = require "wezterm" --[[@as Wezterm]]

local sgsub, ssub, smatch, sformat = string.gsub, string.sub, string.match, string.format
local tconcat = table.concat

---@class Chord.KeyMeta
---@field i string
---@field txt string
---@field bg string
---@field pad? number
---@field name? string

---@class Chord.KeyTableDef
---@field meta Chord.KeyMeta
---@field keys table[]

---@alias Chord.KeyTableDefFn fun(theme: table): Chord.KeyTableDef

---@class Chord
---@field command Chord.CommandApi Command picker and palette entries.
---@field overlay Chord.OverlayApi Grouped key help.
local M = {
  ---@type table<string, string>
  aliases = {},
  ---@type table<string, string>
  modifiers = {},
  ---@private
  _defs = {},
  ---@private
  _hint_entries_cache = nil,
  ---@private
  _modes_cache_key = nil,
  ---@private
  _modes_cache = nil,
  ---@private
  _rev_aliases = nil,
  ---@private
  _registered_commands = {},
  ---@private
  _command_seq = 0,
}

---@type Chord.Logger
local log
-- Keyed by window id: WezTerm passes a fresh window object to every event,
-- so a cache keyed by the object itself would never hit.
local hint_page_cache = {}

---@param s string
---@return string[]
local function split(s)
  return deps.warp().string.split(s, "-", { plain = true, skipempty = true })
end

---Split `C-S-x` into modifiers and key. A trailing `-` is the minus key,
---so `C--` is { "C", "-" } rather than { "C" }.
---@param s string
---@return string[]
local function split_keys(s)
  if s == "-" then
    return { "-" }
  end
  if s:sub(-2) == "--" then
    local keys = split(s:sub(1, -3))
    keys[#keys + 1] = "-"
    return keys
  end
  return split(s)
end

---@return nil
local function clear_caches()
  M._hint_entries_cache = nil
  M._modes_cache_key = nil
  M._modes_cache = nil
  M._rev_aliases = nil
  hint_page_cache = {}
end

---@return nil
local function refresh_config_refs()
  local cfg = config.get()
  M.aliases = cfg.aliases
  M.modifiers = cfg.modifiers
  log = Logger.new("Chord", cfg.log)
  clear_caches()
end

refresh_config_refs()

local temporary = {}
---Hints for temporary native key tables.
---@class Chord.Temporary
M.temporary = {}

local function refresh_hints(event, window, pane)
  local ok, err = pcall(wezterm.emit, event, window, pane)
  if not ok then
    log:error("hint refresh failed: %s", err)
  end
  return ok
end

---Publish hints for an already registered, temporary native key table.
---This does not activate/pop tables or register event handlers.
---The returned release function is idempotent and cannot release a newer session.
---@param window any
---@param pane any
---@param def { name: string, keys: table[], meta: Chord.KeyMeta|function }
---@return function release
function M.temporary.begin(window, pane, def)
  local wid = window:window_id()
  local session = { name = def.name, keys = M.table(def.keys), meta = def.meta }
  local active_pane = window:active_pane() or pane
  if active_pane then
    deps.memo().cache.set(M.__hint_var(wid, active_pane:pane_id(), def.name), 1, { force = true })
  end
  temporary[wid] = session
  refresh_hints("chord-temporary-changed", window, pane)
  return function()
    if temporary[wid] == session then
      temporary[wid] = nil
      refresh_hints("chord-temporary-changed", window, pane)
    end
  end
end

---Resolve only the temporary table currently active in this window.
---@param window any
---@param theme? table
---@return table|nil
function M.temporary.get(window, theme)
  local session = temporary[window:window_id()]
  if session and window:active_key_table() == session.name then
    local meta = session.meta
    if type(meta) == "function" then
      meta = theme and meta(theme) or nil
    end
    return {
      name = session.name,
      keys = session.keys,
      meta = meta,
    }
  end
end

---@param opts? table
---@return Chord
function M.setup(opts)
  config.setup(opts)
  refresh_config_refs()
  return M
end

---@return Chord.Config
function M.config()
  return config.get()
end

local shallow_copy = require("chord.command_options").shallow_copy
local canonical_mods = require("chord.command_options").canonical_mods

---@param value any
---@return boolean
local function is_native_entry(value)
  return type(value) == "table" and value.key ~= nil and value.action ~= nil
end

---@param value any
---@return boolean
local function is_vim_spec(value)
  return type(value) == "table" and (value.lhs ~= nil or value[1] ~= nil)
end

---@param lhs string
---@param mods string[]
---@return string
local function strip_leader(lhs, mods)
  if smatch(lhs, "^<[Ll][Ee][Aa][Dd][Ee][Rr]>") then
    lhs = sgsub(lhs, "^<[Ll][Ee][Aa][Dd][Ee][Rr]>", "")
    mods[#mods + 1] = "LEADER"
  end
  return lhs
end

---@param lhs string
---@return boolean valid
---@return string|nil error_message
function M.validate(lhs)
  if not lhs or type(lhs) ~= "string" or lhs == "" then
    return false, "keymap must be a non-empty string"
  end
  if #lhs == 1 then
    return true
  end

  local test_lhs = lhs
  if smatch(test_lhs, "^<[Ll][Ee][Aa][Dd][Ee][Rr]>") then
    test_lhs = sgsub(test_lhs, "^<[Ll][Ee][Aa][Dd][Ee][Rr]>", "")
    if test_lhs == "" then
      return false, "<leader> needs a key after it"
    end
  end
  if not test_lhs:match "%b<>" then
    return true
  end
  -- One mapping is one key: `<C-w>v` is a sequence, which WezTerm cannot bind.
  if sgsub(test_lhs, "%b<>", "") ~= "" then
    return false, "keymap is one key: nothing may follow or precede <...>"
  end

  local normalized = sgsub(test_lhs, "(%b<>)", function(s)
    return ssub(s, 2, -2)
  end)
  local keys = split_keys(normalized)
  if #keys == 1 then
    return true
  end

  local key = keys[#keys]
  if M.modifiers[key] then
    return false, "keymap cannot end with modifier!"
  end
  for i = 1, #keys - 1 do
    if not M.modifiers[keys[i]] then
      return false, sformat("unknown modifier: %s", keys[i])
    end
  end
  return true
end

---@param lhs string
---@return table|nil entry
---@return string|nil error_message
function M.normalize(lhs)
  local valid, err = M.validate(lhs)
  if not valid then
    return nil, err
  end

  local mods = {}
  if #lhs == 1 then
    return { key = lhs }
  end

  lhs = strip_leader(lhs, mods)
  if not smatch(lhs, "%b<>") then
    return {
      key = lhs,
      mods = #mods > 0 and tconcat(mods, "|") or nil,
    }
  end

  lhs = sgsub(lhs, "(%b<>)", function(s)
    return ssub(s, 2, -2)
  end)
  local keys = split_keys(lhs)
  if #keys == 1 then
    return {
      key = M.aliases[keys[1]] or keys[1],
      mods = #mods > 0 and tconcat(mods, "|") or nil,
    }
  end

  local key = keys[#keys]
  if M.modifiers[key] then
    return nil, "keymap cannot end with modifier!"
  end
  key = M.aliases[key] or key

  for i = 1, #keys - 1 do
    local mod = M.modifiers[keys[i]]
    if not mod then
      return nil, sformat("unknown modifier: %s", keys[i])
    end
    mods[#mods + 1] = mod
  end

  return {
    key = key,
    mods = #mods > 0 and tconcat(mods, "|") or nil,
  }
end

---@param lhs_or_spec string|table
---@param action? any
---@param desc? string
---@return table|nil
function M.key(lhs_or_spec, action, desc)
  if is_native_entry(lhs_or_spec) then
    local entry = shallow_copy(lhs_or_spec)
    if desc ~= nil then
      entry.desc = desc
    end
    return entry
  end

  local lhs = lhs_or_spec
  if type(lhs_or_spec) == "table" then
    lhs = lhs_or_spec.lhs or lhs_or_spec[1]
    action = lhs_or_spec.action or lhs_or_spec.rhs or lhs_or_spec[2]
    desc = lhs_or_spec.desc or lhs_or_spec[3]
  end

  if type(lhs) ~= "string" then
    log:error("cannot map %s without lhs!", tostring(action))
    return nil
  end
  if action == nil then
    log:error("cannot map %s to a nil action!", lhs)
    return nil
  end

  local entry, err = M.normalize(lhs)
  if not entry then
    log:error("invalid keymap %s: %s", lhs, err)
    return nil
  end

  entry.action = action
  if desc ~= nil then
    entry.desc = desc
  end
  return entry
end

---@param lhs_or_spec string|table
---@param action any
---@param target table
---@return nil
function M.map(lhs_or_spec, action, target)
  if not target then
    log:error "cannot add keymap! No table given"
    return nil
  end

  local entry = M.key(lhs_or_spec, action)
  if entry then
    target[#target + 1] = entry
  end
  return nil
end

---@param mappings table[]
---@param target table
---@return nil
function M.map_batch(mappings, target)
  if not mappings then
    log:error "cannot batch map: no mappings provided"
    return nil
  end
  if not target then
    log:error "cannot batch map: no table provided"
    return nil
  end

  local ok, fail = 0, 0
  for idx, mapping in ipairs(mappings) do
    local entry = M.key(mapping)
    if entry then
      target[#target + 1] = entry
      ok = ok + 1
    else
      log:error(
        "invalid mapping format at index %d: expected mapping table, got %s",
        idx,
        type(mapping)
      )
      fail = fail + 1
    end
  end

  log:debug("batch map complete: %d succeeded, %d failed", ok, fail)
  return nil
end

---@param mappings table[]
---@return table[]
function M.table(mappings)
  local key_table = {}
  if not mappings then
    log:error "cannot create key table: no mappings provided"
    return key_table
  end
  M.map_batch(mappings, key_table)
  return key_table
end

---@param config_table table
---@param mappings table[]
---@return nil
function M.maps(config_table, mappings)
  config_table.keys = config_table.keys or {}
  M.map_batch(mappings, config_table.keys)
  return nil
end

---@param name string
---@param def Chord.KeyTableDef|Chord.KeyTableDefFn
---@param theme table
---@return Chord.KeyTableDef|nil
local function resolve_def(name, def, theme)
  if type(def) == "function" then
    return def(theme)
  end
  if type(def) == "table" then
    return def
  end
  log:error("key table '%s' must be a table or function, got %s", name, type(def))
  return nil
end

---@return table
local function proxy_theme()
  local proxy
  proxy = setmetatable({}, {
    __index = function()
      return proxy
    end,
  })
  return proxy
end

---@param entry table
---@return string|nil
local function normalize_entry_ref(entry)
  if type(entry) == "string" then
    local normalized = M.normalize(entry)
    return normalized and M.__entry_lhs(normalized) or nil
  end

  if is_native_entry(entry) then
    return M.__entry_lhs(entry)
  end

  if is_vim_spec(entry) then
    return normalize_entry_ref(entry.lhs or entry[1])
  end

  return nil
end

---@param spec table|nil
---@return any rhs
---@return string|nil desc
local function parse_spec(spec)
  if type(spec) ~= "table" then
    return nil, nil
  end

  if is_native_entry(spec) then
    return spec.action, spec.desc
  end

  if spec.rhs ~= nil then
    return spec.rhs, spec.desc
  end

  if spec.action ~= nil then
    return spec.action, spec.desc
  end

  local rhs = spec[1]
  if rhs == nil then
    return nil, nil
  end
  return rhs, spec[2]
end

---Apply a `{ disable, override, add }` spec to a key list. `native` lists hold
---WezTerm entries (`{ key, mods, action }`), so new entries are normalized;
---otherwise new entries stay in the vim-style `{ lhs, rhs, desc }` shape.
---@param entries table[]
---@param spec table|nil
---@param native boolean
---@return table[]
local function apply_entries(entries, spec, native)
  local out = {}
  for i = 1, #(entries or {}) do
    out[#out + 1] = shallow_copy(entries[i])
  end

  local disabled = {}
  for _, lhs in ipairs(spec and spec.disable or {}) do
    local normalized = normalize_entry_ref(lhs)
    if normalized then
      disabled[normalized] = true
    else
      log:warn("override: cannot disable %s: not a valid keymap", tostring(lhs))
    end
  end

  if next(disabled) then
    local filtered = {}
    for i = 1, #out do
      local lhs = normalize_entry_ref(out[i])
      if not lhs or not disabled[lhs] then
        filtered[#filtered + 1] = out[i]
      end
    end
    out = filtered
  end

  local by_lhs = {}
  for i = 1, #out do
    local lhs = normalize_entry_ref(out[i])
    if lhs then
      by_lhs[lhs] = i
    end
  end

  for lhs, value in pairs(spec and spec.override or {}) do
    local normalized = normalize_entry_ref(lhs)
    local rhs, desc = parse_spec(value)
    if not normalized then
      log:warn("override: cannot override %s: not a valid keymap", tostring(lhs))
    elseif rhs == nil then
      log:warn("override: %s needs { action, description? }, got %s", lhs, type(value))
    else
      local idx = by_lhs[normalized]
      local current = idx and out[idx]
      if current and is_native_entry(current) then
        current.action = rhs
        if desc ~= nil then
          current.desc = desc
        end
      elseif current then
        -- Replace it: `M.key` reads named fields (`lhs`, `rhs`, `desc`) first.
        out[idx] = { lhs, rhs, desc == nil and (current.desc or current[3]) or desc }
      else
        local entry
        if native then
          entry = M.key(lhs, rhs, desc)
        else
          entry = { lhs, rhs, desc }
        end
        if entry then
          out[#out + 1] = entry
          by_lhs[normalized] = #out
        end
      end
    end
  end

  for _, mapping in ipairs(spec and spec.add or {}) do
    local entry
    if native then
      entry = M.key(mapping)
    else
      entry = shallow_copy(mapping)
    end
    if entry then
      out[#out + 1] = entry
    end
  end

  return out
end

---@param config_table table
---@param overrides table
---@return nil
function M.apply_overrides(config_table, overrides)
  if type(overrides) ~= "table" then
    return nil
  end

  local enabled = overrides.enabled or {}

  if enabled.keys == false then
    config_table.keys = {}
  else
    config_table.keys = apply_entries(config_table.keys or {}, overrides.keys or {}, true)
  end

  if enabled.key_tables == false then
    config_table.key_tables = {}
    M._defs = {}
  else
    config_table.key_tables = config_table.key_tables or {}
    local table_specs = overrides.key_tables or {}

    for name, spec in pairs(table_specs) do
      if type(spec) == "table" then
        if spec.enabled == false then
          config_table.key_tables[name] = nil
          M._defs[name] = nil
        else
          local existing = config_table.key_tables[name] or {}
          config_table.key_tables[name] = apply_entries(existing, spec, true)

          local def = M._defs[name]
          if def then
            M._defs[name] = function(theme)
              local resolved = resolve_def(name, def, theme)
              if not resolved then
                return nil
              end

              local next_resolved = {
                meta = resolved.meta,
                keys = apply_entries(resolved.keys or {}, spec, false),
              }
              if next_resolved.meta then
                next_resolved.meta.name = name
              end
              return next_resolved
            end
          end
        end
      end
    end
  end

  clear_caches()
  return nil
end

---@param defs table<string, Chord.KeyTableDef|Chord.KeyTableDefFn>|Chord.Mode
---@return table
local function normalize_table_defs(defs)
  if type(defs) == "table" and defs.__chord_mode then
    return { [defs.name] = defs.def }
  end

  local out = {}
  for name, def in pairs(defs or {}) do
    if type(def) == "table" and def.__chord_mode then
      out[def.name] = def.def
    else
      out[name] = def
    end
  end
  return out
end

---@param config_table table
---@param defs table<string, Chord.KeyTableDef|Chord.KeyTableDefFn>
---@return nil
function M.tables(config_table, defs)
  if not defs then
    log:error "cannot register key tables: no definitions provided"
    return nil
  end

  local table_defs = normalize_table_defs(defs)
  M._defs = table_defs
  clear_caches()

  local proxy = proxy_theme()
  config_table.key_tables = config_table.key_tables or {}

  for name, def in pairs(table_defs) do
    local resolved = resolve_def(name, def, proxy)
    if resolved then
      if resolved.meta then
        resolved.meta.name = name
      end
      if resolved.keys then
        config_table.key_tables[name] = M.table(resolved.keys)
      else
        log:error("key table '%s' is missing a 'keys' field", name)
      end
    end
  end
  return nil
end

---@param theme table
---@return string
local function theme_cache_key(theme)
  return tostring(theme.foreground or "")
    .. "|"
    .. tostring(theme.background or "")
    .. "|"
    .. tostring(theme.ansi and theme.ansi[5] or "")
end

---@param theme table
---@return table<string, Chord.KeyMeta>
function M.get_modes(theme)
  local key = theme_cache_key(theme or {})
  if key == M._modes_cache_key and M._modes_cache then
    return M._modes_cache
  end

  local modes = {}
  for name, def in pairs(M._defs or {}) do
    local resolved = resolve_def(name, def, theme or {})
    if resolved then
      if resolved.meta then
        modes[name] = resolved.meta
      else
        log:warn("key table '%s' has no 'meta' field; skipped in get_modes()", name)
      end
    end
  end

  M._modes_cache_key = key
  M._modes_cache = modes
  return modes
end

---@param name string
---@param theme? table
---@return Chord.KeyMeta|nil
function M.__mode_meta(name, theme)
  local def = M._defs and M._defs[name]
  if not def then
    return nil
  end

  local resolved = resolve_def(name, def, theme or proxy_theme())
  return resolved and resolved.meta or nil
end

---@return table<string, string>
local function get_rev_aliases()
  if not M._rev_aliases then
    local rev = {}
    for vim_key, wez_key in pairs(M.aliases) do
      rev[wez_key] = vim_key
    end
    M._rev_aliases = rev
  end
  return M._rev_aliases
end

local rev_mods = { CTRL = "C", SHIFT = "S", ALT = "A", SUPER = "W" }

---Canonical order, so the same binding always gives the same lhs.
---@param mods_str string
---@return boolean
---@return string[]
local function parse_mods(mods_str)
  local has_leader, parts = false, {}
  for _, mod in ipairs(canonical_mods(mods_str)) do
    if mod == "LEADER" then
      has_leader = true
    else
      parts[#parts + 1] = rev_mods[mod] or mod
    end
  end
  return has_leader, parts
end

---@param display_key string
---@param mod_parts string[]
---@param has_leader boolean
---@return string
local function format_lhs(display_key, mod_parts, has_leader)
  local lhs
  if #mod_parts > 0 then
    lhs = "<" .. tconcat(mod_parts, "-") .. "-" .. display_key .. ">"
  elseif #display_key > 1 then
    lhs = "<" .. display_key .. ">"
  else
    lhs = display_key
  end
  if has_leader then
    lhs = "<leader>" .. lhs
  end
  return lhs
end

---@param entry table
---@return string
M.__entry_lhs = function(entry)
  local display_key = get_rev_aliases()[entry.key] or entry.key
  local has_leader, mod_parts = parse_mods(entry.mods or "")
  return format_lhs(display_key, mod_parts, has_leader)
end

---@param window_id integer|string
---@param pane_id integer|string
---@param name string|nil
---@return string
M.__hint_var = function(window_id, pane_id, name)
  local prefix = config.get().hints.page_cache_prefix or "chord_hint_page"
  return prefix .. "_w" .. window_id .. "_p" .. pane_id .. "_" .. (name or "__keys__")
end

---@param value string
---@return integer
local function width(value)
  value = tostring(value or "")
  if wezterm and type(wezterm.column_width) == "function" then
    return wezterm.column_width(value)
  end
  return #value
end

---@param value string
---@param max_width integer
---@return string
local function truncate(value, max_width)
  if type(wezterm.truncate_right) == "function" then
    return wezterm.truncate_right(value, max_width)
  end
  return ssub(value, 1, max_width)
end

---@param entries table[]
---@return {lhs:string, desc:string}[]
local function collect_raw(entries)
  local raw, signature = {}, {}
  for _, entry in ipairs(entries or {}) do
    signature[#signature + 1] = {
      entry = entry,
      key = entry.key,
      mods = entry.mods,
      desc = entry.desc,
    }
    if entry.desc and entry.desc ~= "" then
      raw[#raw + 1] = { lhs = M.__entry_lhs(entry), desc = entry.desc }
    end
  end
  return raw, signature
end

---@param signature table[]
---@param entries table[]
---@return boolean
local function matches_signature(signature, entries)
  local index = 1
  for _, entry in ipairs(entries or {}) do
    local cached = signature[index]
    if
      not cached
      or cached.entry ~= entry
      or cached.key ~= entry.key
      or cached.mods ~= entry.mods
      or cached.desc ~= entry.desc
    then
      return false
    end
    index = index + 1
  end
  return signature[index] == nil
end

---Page keys live in wezterm.GLOBAL per pane, and WezTerm has no pane-closed
---event. Drop keys of panes that are gone; called only when a new key appears.
---@param cache table memo.cache
local function prune_closed_panes(cache)
  local get_pane = wezterm.mux and wezterm.mux.get_pane
  if type(get_pane) ~= "function" then
    return
  end
  local prefix = config.get().hints.page_cache_prefix or "chord_hint_page"
  for _, key in ipairs(cache.keys { prefix = prefix }) do
    local id = tonumber(key:match "_p(%d+)_")
    local ok, pane = pcall(get_pane, id)
    if id and not (ok and pane) then
      cache.delete(key)
      cache.delete("total_" .. key)
    end
  end
end

---@param raw {lhs:string, desc:string}[]
---@param budget number
---@param separator string
---@return {lhs:string, desc:string}[][]
local function pack_pages(raw, budget, separator)
  local sep_w = width(separator)
  if #raw == 0 then
    return {}
  end

  local pages, page, used = {}, {}, 0
  for _, entry in ipairs(raw) do
    local item, item_w = entry, width(entry.lhs .. " " .. entry.desc)
    if item_w > budget then
      -- Wider than the whole bar: cut the description to fit, or drop the
      -- item when not even its key fits. A page it can't fill is never made.
      local room = budget - width(entry.lhs) - 1
      item = room > 0 and { lhs = entry.lhs, desc = truncate(entry.desc, room) } or nil
      item_w = item and width(item.lhs .. " " .. item.desc) or 0
    end
    if item and #page > 0 and used + sep_w + item_w > budget then
      pages[#pages + 1] = page
      page, used = { item }, item_w
    elseif item then
      if #page > 0 then
        used = used + sep_w
      end
      page[#page + 1] = item
      used = used + item_w
    end
  end
  if #page > 0 then
    pages[#pages + 1] = page
  end
  return pages
end

---@param entries table[]
---@param width_cols integer
---@param window table
---@param name string|nil
---@return {lhs:string, desc:string}[]|nil
---@return string
---@return integer
local function current_page(entries, width_cols, window, name)
  local wid = window and window:window_id()
  local cached = wid and hint_page_cache[wid]
  local pages, ind_w
  local separator = config.get().hints.separator or " / "
  if
    cached
    and cached.entries == entries
    and cached.width == width_cols
    and cached.separator == separator
    and matches_signature(cached.signature, entries)
  then
    pages, ind_w = cached.pages, cached.indicator_width
  else
    local raw, signature = collect_raw(entries)
    pages = pack_pages(raw, width_cols, separator)
    ind_w = 0

    if #pages > 1 then
      local max_ind = sformat(" [%d/%d]", #pages, #pages)
      ind_w = width(max_ind)
      while true do
        if ind_w > width_cols then
          pages = false
          ind_w = 0
          break
        end
        pages = pack_pages(raw, width_cols - ind_w, separator)
        local actual_ind_w = width(sformat(" [%d/%d]", #pages, #pages))
        if actual_ind_w <= ind_w then
          break
        end
        ind_w = actual_ind_w
      end
    end
    if wid then
      hint_page_cache[wid] = {
        entries = entries,
        width = width_cols,
        separator = separator,
        signature = signature,
        pages = pages,
        indicator_width = ind_w,
      }
    end
  end

  local total = pages and #pages or 0
  local cache = deps.memo().cache
  local active_pane = window:active_pane()
  local var_key = M.__hint_var(window:window_id(), active_pane:pane_id(), name)
  local stored = cache.get(var_key)
  if stored == nil then
    prune_closed_panes(cache)
  end
  local page = (type(stored) == "number") and stored or 1
  page = math.max(1, math.min(page, total))
  -- Every redraw lands here: write GLOBAL only when something changed.
  if page ~= stored then
    cache.set(var_key, page, { force = true })
  end
  if cache.get("total_" .. var_key) ~= total then
    cache.set("total_" .. var_key, total, { force = true })
  end

  if total == 0 then
    return nil, "", 0
  end
  if total == 1 then
    return pages[1], "", 0
  end

  local indicator = sformat(" [%d/%d]", page, total)
  local pad = ind_w - width(indicator)
  if pad > 0 then
    indicator = indicator .. string.rep(" ", pad)
  end

  return pages[page], indicator, ind_w
end

---@param config_table table
---@param name string|nil
---@return table[]
local function resolve_entries(config_table, name, window)
  local session = window and M.temporary.get(window)
  if session and session.name == name then
    return session.keys
  end
  local function has_descriptions(entries)
    for _, entry in ipairs(entries or {}) do
      if entry.desc and entry.desc ~= "" then
        return true
      end
    end
    return false
  end

  local function resolve_entries_from_defs(table_name)
    if type(table_name) ~= "string" or table_name == "" then
      return nil
    end

    M._hint_entries_cache = M._hint_entries_cache or {}
    if M._hint_entries_cache[table_name] then
      return M._hint_entries_cache[table_name]
    end

    local def = M._defs and M._defs[table_name]
    if not def then
      return nil
    end

    local resolved = resolve_def(table_name, def, proxy_theme())
    if not resolved or not resolved.keys then
      return nil
    end

    local rebuilt = M.table(resolved.keys)
    M._hint_entries_cache[table_name] = rebuilt
    return rebuilt
  end

  if not name then
    return config_table.keys or {}
  end

  local entries = config_table.key_tables and config_table.key_tables[name]
  if entries and has_descriptions(entries) then
    return entries
  end

  local fallback_entries = resolve_entries_from_defs(name)
  if fallback_entries then
    return fallback_entries
  end

  if not entries then
    log:warn("hint: key table '%s' not found", name)
  end
  return entries or {}
end

M.__resolve_entries = resolve_entries

---@param config_table table
---@param name string|nil
---@param width_cols integer
---@param window table
---@return string
function M.hint(config_table, name, width_cols, window)
  width_cols = math.max(0, math.floor(width_cols))
  local entries = resolve_entries(config_table, name, window)
  local items, indicator, ind_w = current_page(entries, width_cols, window, name)

  if not items then
    return string.rep(" ", width_cols)
  end

  -- pack_pages already fitted every item of the page into the budget.
  local sep = config.get().hints.separator or " / "
  local budget = width_cols - ind_w
  local parts = {}
  for i, item in ipairs(items) do
    parts[i] = item.lhs .. " " .. item.desc
  end

  local body = tconcat(parts, sep)
  local body_w = width(body)
  if body_w < budget then
    body = string.rep(" ", budget - body_w) .. body
  end
  return body .. indicator
end

---@param config_table table
---@param name string|nil
---@param width_cols integer
---@param window table
---@param opts table
---@return table
function M.hint_layout(config_table, name, width_cols, window, opts)
  width_cols = math.max(0, math.floor(width_cols))
  local ribbon = deps.warp().ribbon
  local theme = opts.theme
  local mode_bg = tostring(opts.mode_bg)
  local bg = tostring(theme.tab_bar.background)
  local fg = tostring(theme.foreground)
  local dim_fg = theme.brights and tostring(theme.brights[1]) or fg
  local layout = ribbon:new("HintBar", true)
  local entries = resolve_entries(config_table, name, window)
  local items, indicator, ind_w = current_page(entries, width_cols, window, name)

  if not items then
    layout:append(bg, fg, string.rep(" ", width_cols))
    return layout
  end

  -- pack_pages already fitted every item of the page into the budget.
  local sep = config.get().hints.separator or " / "
  local sep_w = width(sep)
  local budget = width_cols - ind_w
  local used = 0
  for i, item in ipairs(items) do
    used = used + (i > 1 and sep_w or 0) + width(item.lhs .. " " .. item.desc)
  end

  if used < budget then
    layout:append(bg, fg, string.rep(" ", budget - used))
  end

  local function append_lhs(lhs)
    if lhs:sub(1, 1) == "<" and lhs:sub(-1) == ">" then
      layout:append(bg, fg, "<", "Bold")
      layout:append(bg, mode_bg, lhs:sub(2, -2), "Normal")
      layout:append(bg, fg, ">", "Bold")
    else
      layout:append(bg, mode_bg, lhs, "Bold")
    end
  end

  for i, item in ipairs(items) do
    if i > 1 then
      layout:append(bg, dim_fg, sep, "Normal")
    end

    append_lhs(item.lhs)
    layout:append(bg, fg, " " .. item.desc, "Italic")
  end

  if indicator ~= "" then
    layout:append(bg, fg, indicator, "Normal")
  end

  return layout
end

---@param name string|nil
---@param direction number
---@return table
function M.hint_action(name, direction)
  return wezterm.action_callback(function(window, pane)
    local cache = deps.memo().cache
    local active_pane = window:active_pane()
    local pane_id = active_pane and active_pane:pane_id() or pane:pane_id()
    local active_name = window:active_key_table() or name
    local var_key = M.__hint_var(window:window_id(), pane_id, active_name)
    local current = cache.get(var_key)
    local page = (type(current) == "number") and current or 1
    local total = cache.get("total_" .. var_key) or 1

    page = math.max(1, math.min(page, total))
    page = math.max(1, math.min(page + direction, total))
    cache.set(var_key, page, { force = true })
    if
      not M.temporary.get(window)
      or not refresh_hints("chord-hint-page-changed", window, pane)
    then
      window:set_right_status ""
    end
  end)
end

---@class Chord.ConflictEntry
---@field action any
---@field index integer
---@field desc? string

---@class Chord.Conflict
---@field scope string
---@field key string
---@field mods? string
---@field lhs string
---@field entries Chord.ConflictEntry[]

---@class Chord.ConflictOptions
---@field include_key_tables? boolean
---@field include_descriptions? boolean

---@param mods string|nil
---@return string
local function sorted_mods(mods)
  return tconcat(canonical_mods(mods), "|")
end

---@param conflicts table<string, table>
---@param scope string
---@param entry table
---@param index integer
---@param include_descriptions boolean
local function track_conflict(conflicts, scope, entry, index, include_descriptions)
  if type(entry) ~= "table" or entry.key == nil then
    return
  end

  local mods = sorted_mods(entry.mods)
  local key = tostring(entry.key or "")
  local id = scope .. "|" .. mods .. "|" .. key
  local group = conflicts[id]

  if not group then
    group = {
      scope = scope,
      key = key,
      mods = mods ~= "" and mods or nil,
      lhs = M.__entry_lhs(entry),
      entries = {},
    }
    conflicts[id] = group
  end

  local item = {
    action = entry.action,
    index = index,
  }
  if include_descriptions then
    item.desc = entry.desc
  end
  group.entries[#group.entries + 1] = item
end

---@param config_table table
---@param opts? Chord.ConflictOptions
---@return Chord.Conflict[]
function M.conflicts(config_table, opts)
  opts = opts or {}
  config_table = config_table or {}

  local include_key_tables = opts.include_key_tables ~= false
  local include_descriptions = opts.include_descriptions ~= false
  local groups = {}

  for index, entry in ipairs(config_table.keys or {}) do
    track_conflict(groups, "global", entry, index, include_descriptions)
  end

  if include_key_tables and type(config_table.key_tables) == "table" then
    for table_name, entries in pairs(config_table.key_tables) do
      for index, entry in ipairs(entries or {}) do
        track_conflict(groups, "table:" .. tostring(table_name), entry, index, include_descriptions)
      end
    end
  end

  local out = {}
  for _, group in pairs(groups) do
    if #group.entries > 1 then
      out[#out + 1] = group
    end
  end

  table.sort(out, function(a, b)
    if a.scope == b.scope then
      return (a.lhs or "") < (b.lhs or "")
    end
    return a.scope < b.scope
  end)

  return out
end

---A key table definition that can build its own activation binding.
---@class Chord.Mode
---@field __chord_mode boolean
---@field name string
---@field def Chord.KeyTableDef|Chord.KeyTableDefFn
-- luacheck: push ignore 631 (a ---@field description must stay on one line)
---@field activate fun(self: Chord.Mode, lhs: string|table, desc?: string, opts?: Chord.ModeActivateOptions): table|nil Build a key binding that activates this mode. Does not register the key table.
-- luacheck: pop

---@class Chord.ModeActivateOptions
---@field one_shot? boolean
---@field replace_current? boolean
---@field until_unknown? boolean
---@field timeout_milliseconds? integer

---@param name string
---@param def Chord.KeyTableDef|Chord.KeyTableDefFn
---@return Chord.Mode
function M.mode(name, def)
  local mode = {
    __chord_mode = true,
    name = name,
    def = def,
  }

  ---@param lhs string|table
  ---@param desc? string
  ---@param opts? Chord.ModeActivateOptions
  ---@return table|nil
  function mode:activate(lhs, desc, opts)
    opts = opts or {}
    local resolved = type(self.def) == "table" and self.def or {}
    local action_opts = {
      name = self.name,
      one_shot = opts.one_shot,
    }

    if action_opts.one_shot == nil then
      action_opts.one_shot = resolved.one_shot
    end
    if action_opts.one_shot == nil then
      action_opts.one_shot = false
    end
    if opts.replace_current ~= nil then
      action_opts.replace_current = opts.replace_current
    end
    if opts.until_unknown ~= nil then
      action_opts.until_unknown = opts.until_unknown
    end
    if opts.timeout_milliseconds ~= nil then
      action_opts.timeout_milliseconds = opts.timeout_milliseconds
    end

    return M.key(lhs, wezterm.action.ActivateKeyTable(action_opts), desc)
  end

  return mode
end

local command_api
local overlay_api

---@param loader fun(): table
---@return table
local function lazy_proxy(loader)
  return setmetatable({}, {
    __index = function(_, key)
      return loader()[key]
    end,
    __newindex = function(_, key, value)
      loader()[key] = value
    end,
  })
end

---@return table
local function load_command()
  if not command_api then
    command_api = require "chord.command"(M)
  end
  return command_api
end

---@return table
function M.__command_api()
  return load_command()
end

---@type Chord.CommandApi
M.command = lazy_proxy(load_command)

---@return table
local function load_overlay()
  if not overlay_api then
    overlay_api = require "chord.overlay"(M, load_command())
  end
  return overlay_api
end

---@type Chord.OverlayApi
M.overlay = lazy_proxy(load_overlay)

return M
