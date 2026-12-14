---@module "chord.logger"

local deps = require "chord.deps"
local wezterm = require "wezterm" --[[@as Wezterm]]

---Chord's logger: a warp.log logger with chord's own threshold. Only when warp
---has no `log` (an old clone) does it fall back to WezTerm's log functions.
---@class Chord.Logger
---@field debug fun(self: Chord.Logger, message: any, ...: any)
---@field info fun(self: Chord.Logger, message: any, ...: any)
---@field warn fun(self: Chord.Logger, message: any, ...: any)
---@field error fun(self: Chord.Logger, message: any, ...: any)
local M = {}

local levels = { DEBUG = 0, INFO = 1, WARN = 2, ERROR = 3 }
local sinks = { [0] = "log_info", [1] = "log_info", [2] = "log_warn", [3] = "log_error" }

---@param value any
---@return integer
local function resolve_threshold(value)
  if type(value) == "number" then
    return value
  end
  return levels[tostring(value or "WARN"):upper()] or levels.WARN
end

---Fallback for a warp without `log`.
local Fallback = {}
Fallback.__index = Fallback

for name, level in pairs(levels) do
  Fallback[name:lower()] = function(self, message, ...)
    if not self.enabled or level < self.threshold then
      return
    end
    local n, args = select("#", ...), { ... }
    for i = 1, n do
      args[i] = type(args[i]) == "string" and args[i] or tostring(args[i])
    end
    local ok, text = pcall(string.format, tostring(message), table.unpack(args, 1, n))
    wezterm[sinks[level]](("[%s] %s"):format(self.tag, ok and text or tostring(message)))
  end
end

---@param tag string
---@param cfg? Chord.LogConfig
---@return Chord.Logger
function M.new(tag, cfg)
  cfg = cfg or {}
  local warp = deps.optional "warp"
  local log = warp and warp.log
  if log and type(log.new) == "function" then
    -- Never call log.setup here: its config is shared by every plugin.
    local logger = log.new(tag, cfg.enabled ~= false)
    logger.threshold = resolve_threshold(cfg.threshold)
    return logger
  end
  return setmetatable({
    tag = tag,
    enabled = cfg.enabled ~= false,
    threshold = resolve_threshold(cfg.threshold),
  }, Fallback)
end

return M
