# codefish

A Stockfish-style implementation partner for Neovim.

You keep a **planner** session (a pi TUI in another tmux pane) for strategy and
architecture. `codefish` is the **pair**: a second pi session that lives inside
Neovim, sees your editor, carries the editing session's memory, and takes the
boring parts. It is seeded from the planner on demand and never writes back to
it — you paste its handoff note into the planner yourself.

```
planner (pi pane) ──:PairInit──────────────► codefish pair (in nvim)
  keeps running                               own thread, editor eyes
      ▲                                           │ edits, asides, questions
      │ manual paste of the handoff note           │ "do the same here"
      └────────── :PairRefresh ◄──────────────────┘
                   summarize pair's own work
                   re-read planner jsonl from disk
                   new pair session = planner context + handoff note
```

## Requirements

- Neovim ≥ 0.10 (uses `vim.uv`, `vim.json`, `vim.fn.getregion`, `vim.ui.select`)
- [`pi`](https://github.com/earendil-works/pi) on `PATH` (tested against 1.10.0)
- The pi extension in `pi/pair.ts` ships with this plugin; you don't install it
  separately. Your `pi` install needs a configured provider/model for the repo.

## Install (lazy.nvim)

```lua
{
  dir = "/home/you/Workspace/codefish", -- or "tchaudhry91/codefish" for GitHub
  config = function()
    require("codefish").setup({
      keys = true,
      width = 45,
      height = 12,
    })
  end,
}
```

`setup` creates the user commands and, when `keys = true`, two keymaps:

| key | action |
|---|---|
| `<leader>p` | toggle the pair panel |
| `<leader>pa` | ask the pair (normal mode, or visual mode to attach the selection) |

## Commands

| command | what it does |
|---|---|
| `:PairInit` | pick a planner session for this repo (most recent, or a picker if several) and seed the pair from it |
| `:PairRefresh` | summarize the pair's own work, re-read the planner, start a new pair session with both; the handoff note is shown in the panel for you to paste into the planner |
| `:PairAsk <question>` | send a prompt to the pair |
| `:PairPulse [topic]` | ask the pair for a short observation (a pulse); no topic = "look at what I'm doing and say something useful" |
| `:PairToggle` | show / hide the panel |
| `:PairStop` | stop the pair process for this session |

## Panel and placement

The panel is an ordinary Neovim buffer (`codefish://pair`, `buftype=nofile`),
so your colors, search, `jk`, and scrolling all work. It streams the pair's
answers and shows prompts, tool activity, and the handoff note.

**Placement is yours.** By default the panel opens as a `45`-column left
`vsplit`. Pass `open = function(buf, cfg)` to place it however you like — for
example below `nvim-tree` in a shared left column:

```lua
require("codefish").setup({
  width = 45,
  keys = true,
  open = function(buf)
    -- reuse the left column: nvim-tree on top, codefish below
    local tree = require("nvim-tree.view")
    if tree.is_visible() then
      local tree_win = tree.get_winnr()
      vim.api.nvim_set_current_win(tree_win)
      vim.cmd("belowright split")
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
      vim.api.nvim_win_set_height(win, 12)
      vim.wo[win].number = false
      vim.wo[win].relativenumber = false
      vim.wo[win].signcolumn = "no"
      vim.wo[win].list = false
      return win
    end
    return nil -- fall back to the default vsplit
  end,
})
```

Return a window id from `open`, or nil to accept the default.

## Configuration

| key | default | meaning |
|---|---|---|
| `cmd` | `{ "pi" }` | command used to spawn the pair |
| `pi_args` | `{}` | extra args passed to pi |
| `width` | `45` | default panel width |
| `height` | `12` | height hint (for your own `open` function) |
| `open` | `nil` | `function(buf, cfg) -> win|nil` custom placement |
| `keys` | `false` | install the default keymaps |
| `keymaps` | `{ toggle = "<leader>p", ask = "<leader>pa" }` | |
| `session_dir` | `nil` | override the throwaway pair session dir |
| `extension` | `nil` | override the path to `pi/pair.ts` |
| `env` | `{}` | extra environment for the pi child |
| `model` | `nil` | `--model` override |
| `thinking` | `nil` | `--thinking` override |

Pair sessions live under `$XDG_STATE_HOME/codefish/<repo-hash>/` (outside
`~/.pi/agent/sessions`), so they are throwaway and never synced by anything
that scans pi's session store. They are still resumable:
`pi --session-dir <dir> --resume`.

## How it works

- The plugin hosts a unix socket (`$XDG_RUNTIME_DIR/codefish-<hash>.sock`) and
  spawns `pi --mode rpc -e pi/pair.ts --session-dir <dir> --pair`, passing the
  socket path in `CODE_EDITOR_SOCKET`.
- `pi/pair.ts` is the pair extension. When `--pair` is set it
  - adds the pair prompt as a system-prompt section,
  - registers the `editor_*` tools (`editor_state`, `editor_buffers`,
    `editor_diagnostics`, `editor_open`, `editor_goto`),
  - attaches a one-line editor state to every user prompt,
  - provides `/pair-init`, `/pair-refresh`.
- `:PairInit` copies the planner's active context (`buildSessionContext`,
  minus system messages) into a fresh pair session and records the planner path
  in a `codefish-seed` custom entry.
- `:PairRefresh` summarizes the pair's own entries since the last seed with
  pi's `generateBranchSummary`, re-reads the planner from its JSONL, and starts
  a new pair session (with `parentSession` set to the previous one) containing
  the fresh planner context, a `codefish-seed` marker, and the handoff note
  displayed for you to paste into the planner.

The planner is only ever read.

## Tests

`test/` has headless checks for the pure parts (planner context building,
socket round-trip). Run `test/run.sh`.

## License

MIT
