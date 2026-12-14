local chord = require "chord.api"

describe("chord normalization", function()
  before_each(function()
    chord.setup {
      log = { enabled = false },
    }
  end)

  it("normalizes vim-style modifiers", function()
    assert.same({
      key = "v",
      mods = "CTRL|SHIFT",
    }, chord.normalize "<C-S-v>")
  end)

  it("normalizes leader mappings", function()
    assert.same({
      key = "p",
      mods = "LEADER",
    }, chord.normalize "<leader>p")
  end)

  it("normalizes aliases and function keys", function()
    assert.same({ key = "Enter" }, chord.normalize "<CR>")
    assert.same({
      key = "F12",
      mods = "SHIFT",
    }, chord.normalize "<S-F12>")
  end)

  it("rejects invalid modifier-only mappings", function()
    local ok, err = chord.validate "<C-S>"
    assert.is_false(ok)
    assert.equal("keymap cannot end with modifier!", err)
  end)

  it("rejects a bare leader and key sequences, which WezTerm cannot bind", function()
    assert.same({ false, "<leader> needs a key after it" }, { chord.validate "<leader>" })
    assert.same(
      { nil, "keymap is one key: nothing may follow or precede <...>" },
      { chord.normalize "<C-w>v" }
    )
    assert.is_false((chord.validate "x<C-a>"))
    assert.is_true((chord.validate "<leader><C-a>"))
  end)

  it("reconstructs vim-style labels from wezterm entries", function()
    assert.equal(
      "<C-S-v>",
      chord.__entry_lhs {
        key = "v",
        mods = "CTRL|SHIFT",
      }
    )
    assert.equal(
      "<leader>p",
      chord.__entry_lhs {
        key = "p",
        mods = "LEADER",
      }
    )
  end)

  it("reads a trailing dash as the minus key", function()
    assert.same({ key = "-", mods = "CTRL" }, chord.normalize "<C-->")
    assert.same({ key = "-", mods = "CTRL|SHIFT" }, chord.normalize "<C-S-->")
    assert.same({ key = "-" }, chord.normalize "<->")
    assert.same({ key = "-", mods = "CTRL" }, chord.normalize "<C-minus>")
  end)
end)
