local chord = require "chord.api"
local deps = require "chord.deps"
local wezterm = require "wezterm"

local function reset()
  chord.setup {
    log = { enabled = false },
  }
  chord.command.clear()
  chord.apply_overrides({}, { enabled = { key_tables = false } })
  deps._cache = {}
  wezterm._logs = {}
  wezterm._format_calls = {}
  wezterm._set_default_keys {}
end

local function new_window()
  local calls = {}
  local win = {
    perform_action = function(_, action, pane)
      calls[#calls + 1] = {
        action = action,
        pane = pane,
      }
    end,
  }
  return win, {}, calls
end

local function has_log(pattern)
  for _, item in ipairs(wezterm._logs or {}) do
    if tostring(item.message):find(pattern, 1, true) then
      return true
    end
  end
  return false
end

describe("chord command picker", function()
  before_each(reset)

  it("collects registered commands and described config keys", function()
    chord.command.register {
      id = "ssh-prod",
      label = "SSH: production",
      action = "ssh-action",
    }

    local config = {}
    chord.maps(config, {
      { "<leader>p", "palette", "command palette" },
      { "x", "hidden" },
    })

    local commands = chord.command.collect(config)

    assert.equal(2, #commands)
    assert.equal("ssh-prod", commands[1].id)
    assert.equal("SSH: production", commands[1].label)
    assert.equal("<leader>p", commands[2].lhs)
    assert.equal("command palette", commands[2].label)
  end)

  it("can include undocumented config keys", function()
    local config = {}
    chord.maps(config, {
      { "x", "xray" },
    })

    local commands = chord.command.collect(config, {
      include_undocumented = true,
    })

    assert.equal(1, #commands)
    assert.equal("x", commands[1].lhs)
    assert.equal("xray", commands[1].label)
  end)

  it("collects key table commands using chord metadata", function()
    local config = {}
    chord.tables(config, {
      mode = {
        meta = { i = "M", txt = "MODE", bg = "#111111" },
        keys = {
          { "a", "alpha", "alpha" },
          { "b", "bravo" },
        },
      },
    })

    local commands = chord.command.collect(config)

    assert.equal(1, #commands)
    assert.equal("key_table", commands[1].source)
    assert.equal("mode", commands[1].table_name)
    assert.equal("a", commands[1].lhs)
    assert.equal("alpha", commands[1].label)
  end)

  it("dedupes defaults against user keys", function()
    local config = {}
    chord.maps(config, {
      { "<C-c>", "copy-user", "copy" },
    })

    wezterm._set_default_keys {
      { key = "c", mods = "CTRL", action = "copy-default" },
      { key = "v", mods = "CTRL", action = { PasteFrom = "Clipboard" } },
    }

    local commands = chord.command.collect(config, {
      include_defaults = true,
    })

    assert.equal(2, #commands)
    assert.equal("copy-user", commands[1].action)
    assert.equal("PasteFrom", commands[2].label)
    assert.equal("default", commands[2].source)
  end)

  it("opens an InputSelector and performs the selected command", function()
    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local action = chord.command.action(config, {
      title = "Run command",
    })
    local win, pane, calls = new_window()

    action.callback(win, pane)

    local selector = calls[1].action
    assert.equal("InputSelector", selector.type)
    assert.equal("Run command", selector.args.title)
    assert.equal("a  alpha", selector.args.choices[1].label)

    selector.args.action.callback(win, pane, selector.args.choices[1].id)

    assert.equal("alpha-action", calls[2].action)
    assert.equal(pane, calls[2].pane)
  end)

  it("applies a trigger binding without listing the picker itself", function()
    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local action = chord.command.apply(config, {
      key = "<leader><Space>",
    })

    assert.equal(action, config.keys[2].action)
    assert.equal("<leader><Space>", chord.__entry_lhs(config.keys[2]))

    local commands = chord.command.collect(config)
    assert.equal(1, #commands)
    assert.equal("alpha", commands[1].label)
  end)

  it("filters commands by source and table", function()
    chord.command.register {
      id = "registered",
      label = "registered",
      action = "registered-action",
    }

    local config = {}
    chord.maps(config, {
      { "g", "global-action", "global" },
    })
    chord.tables(config, {
      alpha = {
        meta = { i = "A", txt = "ALPHA", bg = "#111111" },
        keys = {
          { "a", "alpha-action", "alpha" },
        },
      },
      beta = {
        meta = { i = "B", txt = "BETA", bg = "#222222" },
        keys = {
          { "b", "beta-action", "beta" },
        },
      },
    })
    wezterm._set_default_keys {
      { key = "d", mods = "CTRL", action = "default-action" },
    }

    local table_commands = chord.command.collect(config, {
      sources = { "key_table" },
      tables = { "alpha" },
    })
    assert.equal(1, #table_commands)
    assert.equal("alpha", table_commands[1].label)
    assert.equal("alpha", table_commands[1].table_name)

    local global_commands = chord.command.collect(config, {
      sources = { "global" },
    })
    assert.equal(1, #global_commands)
    assert.equal("keys", global_commands[1].source)

    local default_commands = chord.command.collect(config, {
      sources = { "defaults" },
    })
    assert.equal(1, #default_commands)
    assert.equal("default", default_commands[1].source)
  end)

  it("ignores excluded key tables", function()
    local config = {}
    chord.tables(config, {
      alpha = {
        meta = { i = "A", txt = "ALPHA", bg = "#111111" },
        keys = {
          { "a", "alpha-action", "alpha" },
        },
      },
      beta = {
        meta = { i = "B", txt = "BETA", bg = "#222222" },
        keys = {
          { "b", "beta-action", "beta" },
        },
      },
    })

    local commands = chord.command.collect(config, {
      sources = { "tables" },
      exclude_tables = { "alpha" },
    })

    assert.equal(1, #commands)
    assert.equal("beta", commands[1].table_name)
  end)

  it("accepts map-style table filters", function()
    local config = {}
    chord.tables(config, {
      alpha = {
        meta = { i = "A", txt = "ALPHA", bg = "#111111" },
        keys = {
          { "a", "alpha-action", "alpha" },
        },
      },
      beta = {
        meta = { i = "B", txt = "BETA", bg = "#222222" },
        keys = {
          { "b", "beta-action", "beta" },
        },
      },
    })

    local commands = chord.command.collect(config, {
      sources = { key_tables = true },
      tables = { alpha = true, beta = true },
      exclude_tables = { beta = true },
    })

    assert.equal(1, #commands)
    assert.equal("alpha", commands[1].table_name)
  end)

  it("warns and ignores invalid source names", function()
    chord.setup {
      log = { enabled = true, threshold = "warn" },
    }

    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local commands = chord.command.collect(config, {
      sources = { "unknown", "keys" },
    })

    assert.equal(1, #commands)
    assert.equal("alpha", commands[1].label)
    assert.is_true(has_log "invalid source 'unknown' ignored")
  end)

  it("builds styled picker labels with wezterm.format", function()
    local config = {}
    chord.tables(config, {
      mode = {
        meta = { i = "M", txt = "MODE", bg = "#111111" },
        keys = {
          { "a", "alpha-action", "alpha" },
        },
      },
    })

    local action = chord.command.action(config, {
      sources = { "key_table" },
      style = {
        enabled = true,
        formatter = "wezterm",
        mode_colors = {
          mode = { fg = "#000000", bg = "#ffffff" },
        },
      },
    })
    local win, pane, calls = new_window()

    action.callback(win, pane)

    local selector = calls[1].action
    assert.equal("[mode] a  alpha", selector.args.choices[1].label)
    assert.equal(1, #wezterm._format_calls)
    assert.equal("ResetAttributes", wezterm._format_calls[1][5])
  end)

  it("ignores unresolved mode proxy colors when styling picker labels", function()
    local config = {}
    chord.tables(config, {
      mode = function(theme)
        return {
          meta = { i = "M", txt = "MODE", bg = theme.ansi[2] },
          keys = {
            { "a", "alpha-action", "alpha" },
          },
        }
      end,
    })

    local action = chord.command.action(config, {
      sources = { "key_table" },
      style = {
        enabled = true,
        formatter = "wezterm",
        color_by = "mode",
      },
    })
    local win, pane, calls = new_window()

    action.callback(win, pane)

    local selector = calls[1].action
    assert.equal("[mode] a  alpha", selector.args.choices[1].label)
    for _, item in ipairs(wezterm._format_calls[1]) do
      if item.Foreground then
        assert.equal("string", type(item.Foreground.Color))
      end
      if item.Background then
        assert.equal("string", type(item.Background.Color))
      end
    end
  end)

  it("falls back from ribbon picker labels to wezterm.format", function()
    chord.setup { log = { enabled = true, threshold = "warn" } }
    local warp = require("chord.deps").warp()
    local original_ribbon = warp.ribbon
    warp.ribbon = nil

    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local action = chord.command.action(config, {
      style = {
        enabled = true,
        formatter = "ribbon",
      },
    })
    local win, pane, calls = new_window()

    action.callback(win, pane)

    warp.ribbon = original_ribbon

    local selector = calls[1].action
    assert.equal("[keys] a  alpha", selector.args.choices[1].label)
    assert.equal(1, #wezterm._format_calls)
    -- A warp without ribbon gives no error value: name the cause, not "nil".
    assert.is_true(has_log "falling back to wezterm.format: warp.ribbon missing")
  end)

  it("warns and uses decorated text for unknown style formatters", function()
    chord.setup {
      log = { enabled = true, threshold = "warn" },
    }

    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local action = chord.command.action(config, {
      style = {
        enabled = true,
        formatter = "unknown",
      },
    })
    local win, pane, calls = new_window()

    action.callback(win, pane)

    local selector = calls[1].action
    assert.equal("[keys] a  alpha", selector.args.choices[1].label)
    assert.equal(0, #wezterm._format_calls)
    assert.is_true(has_log "invalid formatter 'unknown', using plain labels")
  end)

  it("keeps command ordering stable across sources", function()
    chord.command.register_many {
      { id = "registered-1", label = "registered one", action = "registered-one-action" },
      { id = "registered-2", label = "registered two", action = "registered-two-action" },
    }

    local config = {}
    chord.maps(config, {
      { "g", "global-one-action", "global one" },
      { "h", "global-two-action", "global two" },
    })
    chord.tables(config, {
      zeta = {
        meta = { i = "Z", txt = "ZETA", bg = "#333333" },
        keys = {
          { "z", "zeta-action", "zeta" },
        },
      },
      alpha = {
        meta = { i = "A", txt = "ALPHA", bg = "#111111" },
        keys = {
          { "a", "alpha-action", "alpha" },
        },
      },
    })
    wezterm._set_default_keys {
      { key = "d", mods = "CTRL", action = "default-one-action", desc = "default one" },
      { key = "e", mods = "CTRL", action = "default-two-action", desc = "default two" },
    }

    local commands = chord.command.collect(config, {
      include_defaults = true,
    })

    local labels = {}
    for _, cmd in ipairs(commands) do
      labels[#labels + 1] = cmd.label
    end

    assert.same({
      "registered one",
      "registered two",
      "global one",
      "global two",
      "alpha",
      "zeta",
      "default one",
      "default two",
    }, labels)
  end)

  it("lists the entry WezTerm runs when one list binds a key twice", function()
    local config = {}
    chord.maps(config, { { "<leader>a", "OLD", "old" } })
    chord.apply_overrides(config, { keys = { add = { { "<leader>a", "NEW", "new" } } } })

    local commands = chord.command.collect(config)

    assert.equal(1, #commands)
    assert.equal("new", commands[1].label)
    assert.equal("NEW", commands[1].action)
  end)

  it("gives every listed command its own id when dedupe is off", function()
    local config = {}
    chord.maps(config, {
      { "<leader>a", "first", "first" },
      { "<leader>a", "second", "second" },
    })

    local action = chord.command.action(config, { dedupe = false })
    local win, pane, calls = new_window()
    action.callback(win, pane)

    local selector = calls[1].action
    local first, second = selector.args.choices[1], selector.args.choices[2]
    assert.are_not.equal(first.id, second.id)

    selector.args.action.callback(win, pane, first.id)
    assert.equal("first", calls[2].action)
  end)

  it("generates command palette entries", function()
    local config = {}
    chord.maps(config, {
      { "a", "alpha-action", "alpha" },
    })

    local entries = chord.command.palette(config, {
      prefix = "Chord: ",
      include_lhs = true,
      icon = "md_keyboard",
    })

    assert.equal(1, #entries)
    assert.equal("Chord: a alpha", entries[1].brief)
    assert.equal("alpha-action", entries[1].action)
    assert.equal("md_keyboard", entries[1].icon)
  end)
end)
