-- Loaded by Neovim's plugin loader. The plugin works out of the box with
-- defaults; users can call require("codefish").setup({ ... }) to configure it
-- (lazy.nvim does this for them via `opts`).
if vim.g.loaded_codefish == 1 then
  return
end
vim.g.loaded_codefish = 1

-- Commands are created in setup() so the config is known; lazy users get them
-- when the plugin loads. Eager users may never call setup, so create them here
-- with defaults and let a later setup() override the config.
require('codefish').setup()
