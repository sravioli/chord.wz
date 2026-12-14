local chord = require "chord.api"

describe("chord overrides", function()
  before_each(function()
    chord.setup {
      log = { enabled = false },
    }
  end)

  it("disables, overrides, and adds top-level keys", function()
    local config = {}
    chord.maps(config, {
      { "<C-S-c>", "copy", "copy" },
      { "<C-S-v>", "paste", "paste" },
    })

    chord.apply_overrides(config, {
      keys = {
        disable = { "<C-S-c>" },
        override = {
          ["<C-S-v>"] = { "paste-primary", "paste primary" },
        },
        add = {
          { "<leader>x", "extra", "extra" },
        },
      },
    })

    assert.same({
      { key = "v", mods = "CTRL|SHIFT", action = "paste-primary", desc = "paste primary" },
      { key = "x", mods = "LEADER", action = "extra", desc = "extra" },
    }, config.keys)
  end)

  it("updates key table config and raw definitions used by hints", function()
    local config = {}
    chord.tables(config, {
      mode = {
        meta = { i = "M", txt = "MODE", bg = "#111" },
        keys = {
          { "a", "alpha", "alpha" },
          { "b", "beta", "beta" },
        },
      },
    })

    chord.apply_overrides(config, {
      key_tables = {
        mode = {
          disable = { "a" },
          override = {
            b = { "bravo", "bravo" },
          },
          add = {
            { "c", "charlie", "charlie" },
          },
        },
      },
    })

    assert.same({
      { key = "b", action = "bravo", desc = "bravo" },
      { key = "c", action = "charlie", desc = "charlie" },
    }, config.key_tables.mode)
  end)

  it("matches entries whatever the order or spelling of their modifiers", function()
    local config = {
      keys = {
        { key = "a", mods = "SHIFT|CTRL", action = "a", desc = "a" },
        { key = "Escape", mods = "NONE", action = "esc", desc = "esc" },
        { key = "x", mods = "CMD", action = "x", desc = "x" },
        { key = "v", mods = "SHIFT|CTRL", action = "paste", desc = "paste" },
      },
    }

    chord.apply_overrides(config, {
      keys = {
        disable = { "<C-S-a>", "<ESC>", "<W-x>" },
        override = { ["<C-S-v>"] = { "paste-primary", "paste primary" } },
      },
    })

    -- One entry, replaced in place: no second live binding for <C-S-v>.
    assert.same({
      { key = "v", mods = "SHIFT|CTRL", action = "paste-primary", desc = "paste primary" },
    }, config.keys)
    assert.equal("<ESC>", chord.__entry_lhs { key = "Escape", mods = "NONE" })
  end)

  it("overrides named-field entries in the definitions hints and pickers read", function()
    local config = {}
    chord.tables(config, {
      mode = {
        meta = { i = "M", txt = "MODE", bg = "#111" },
        keys = { { lhs = "a", rhs = "X", desc = "old" }, { lhs = "b", rhs = "B", desc = "b" } },
      },
    })
    chord.apply_overrides(config, {
      key_tables = { mode = { override = { a = { "Y", "new" }, b = { "B2" } } } },
    })

    -- effective_config() has no descriptions, so chord reads its definitions.
    local entries = chord.__resolve_entries({ key_tables = {} }, "mode")
    assert.same({
      { key = "a", action = "Y", desc = "new" },
      { key = "b", action = "B2", desc = "b" },
    }, entries)
  end)

  it("warns about disable and override input it cannot use", function()
    local wezterm = require "wezterm"
    chord.setup { log = { enabled = true, threshold = "warn" } }
    wezterm._logs = {}
    local config = { keys = { { key = "a", mods = "CTRL", action = "a" } } }

    chord.apply_overrides(config, {
      keys = {
        disable = { "<Ctrl-a>" },
        override = { ["<C-a>"] = "ActivateCopyMode", ["<X-b>"] = { "b" } },
      },
    })

    local messages = {}
    for _, item in ipairs(wezterm._logs) do
      messages[#messages + 1] = item.message
    end
    table.sort(messages)
    assert.same({
      "[Chord] override: <C-a> needs { action, description? }, got string",
      "[Chord] override: cannot disable <Ctrl-a>: not a valid keymap",
      "[Chord] override: cannot override <X-b>: not a valid keymap",
    }, messages)
    assert.equal("a", config.keys[1].action)
  end)
end)
