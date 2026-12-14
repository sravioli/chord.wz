local Logger = require "chord.logger"
local deps = require "chord.deps"
local wezterm = require "wezterm"

describe("chord logger", function()
  local function use_warp(warp)
    deps._cache = {}
    package.loaded["warp.api"] = warp
  end

  before_each(function()
    use_warp(nil)
    wezterm._logs = {}
  end)

  after_each(function()
    use_warp(nil)
  end)

  describe("on warp.log", function()
    -- The real sibling warp.log (the shared mock warp has no `log`).
    -- selene: allow(incorrect_standard_library_use)
    package.path = "../warp.wz/plugin/?/init.lua;" .. package.path
    local warp_log = require "warp.log"

    before_each(function()
      use_warp { log = warp_log }
    end)

    it("is a warp.log logger with chord's own threshold", function()
      local logger = Logger.new("Test", { threshold = "error" })

      logger:warn "hidden"
      logger:error("error %s", { value = true })

      -- chord's threshold wins over warp.log's shared WARN default.
      assert.equal(3, logger.threshold)
      assert.equal(1, #wezterm._logs)
      assert.equal("error", wezterm._logs[1].level)
      assert.truthy(wezterm._logs[1].message:find "^%[Test%] error table:")
    end)

    it("never changes warp.log's shared config", function()
      local before = warp_log.config.get().threshold
      Logger.new("Test", { threshold = "debug" }):debug "shown"

      assert.equal(before, warp_log.config.get().threshold)
      assert.same({ level = "info", message = "[Test] DEBUG: shown" }, wezterm._logs[1])
    end)

    it("honors a disabled logger", function()
      Logger.new("Off", { enabled = false, threshold = 0 }):error "hidden"
      assert.same({}, wezterm._logs)
    end)
  end)

  describe("without warp.log", function()
    it("writes formatted messages to wezterm's log functions", function()
      local logger = Logger.new("Test", { threshold = "debug" })

      logger:debug("debug %s", "message")
      logger:warn("warn %s", { value = true })
      logger:error("%d", "not-a-number")

      assert.same({ level = "info", message = "[Test] debug message" }, wezterm._logs[1])
      assert.equal("warn", wezterm._logs[2].level)
      assert.truthy(wezterm._logs[2].message:find "^%[Test%] warn table:")
      -- A failed format falls back to the raw message.
      assert.same({ level = "error", message = "[Test] %d" }, wezterm._logs[3])
    end)

    it("honors disabled loggers and numeric thresholds", function()
      Logger.new("Disabled", { enabled = false, threshold = 0 }):error "hidden"

      local logger = Logger.new("Numeric", { threshold = 3 })
      logger:warn "hidden"
      logger:error "visible"

      assert.same({ { level = "error", message = "[Numeric] visible" } }, wezterm._logs)
    end)
  end)
end)
