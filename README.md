# omp.nvim

[![CI](https://github.com/rauls-kjarners/omp.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/rauls-kjarners/omp.nvim/actions/workflows/ci.yml)
[![npm version](https://img.shields.io/npm/v/omp.nvim.svg)](https://www.npmjs.com/package/omp.nvim)

A seamless integration bridge between Neovim and the Oh My Pi (OMP) coding agent.

This plugin allows an active OMP terminal session to perfectly track your cursor, active file, and visual selections inside Neovim. It updates the OMP interface dynamically so the AI always knows exactly what you are looking at.

## Features

- **Zero-Config Context:** The AI instantly knows your active file—no need to type out paths.
- **Line-Level Precision:** Sends exact line numbers (e.g., `src/main.ts:42`).
- **Visual Selection Support:** Highlights exact code blocks (e.g., `src/main.ts:40-50`).
- **Non-Blocking:** Uses `libuv` Unix sockets for zero impact on editor performance.

## Requirements

- Neovim >= 0.11.0
- Oh My Pi >= 18.11.3

## Installation & Setup

1. Install `omp` on PATH. The managed terminal loads this checkout's `src/extension.ts`
   with `-e`; include `src/` when packaging the plugin. For standalone OMP sessions,
   install the extension separately for cursor context only.

2. **Configure Neovim (LazyVim / lazy.nvim):**
   Add the following to your Neovim plugin configuration (e.g., `~/.config/nvim/lua/plugins/omp.lua`):

   ```lua
   return {
     {
       "rauls-kjarners/omp.nvim",
       event = "VeryLazy",
       config = function()
         require("omp").setup()
       end,
     }
   }
   ```

3. Use `:OmpToggle`, `:OmpFocus`, `:OmpHide`, `:OmpFullscreen`, and `:OmpFloat`. Example:

   ```lua
   local omp = require("omp")
   omp.setup({
     terminal = { floating = true, compact = true },
     review = {
       quickfix = { position = "right", size = 32, auto_open = true, auto_close = true },
       mappings = { accept_hunk = "ct", reject_hunk = "co", reject_with_reason = "cr",
                    next_hunk = "]x", prev_hunk = "[x" },
     },
   })
   vim.keymap.set("n", "<leader>ao", omp.toggle)
   vim.keymap.set("x", "<leader>ar", omp.reference, { desc = "Add selection reference to OMP" })
   ```

`:OmpFloat` opens or focuses a floating window. `terminal.floating = true` makes
it the default view. `:OmpHide`, `:close`, or toggling the float off hides the
window without stopping OMP. Reopening it keeps the same session and draft.
Exiting OMP closes its terminal window, regardless of exit status.

The Visual mapping adds a `path:start-end` reference to the managed OMP
composer without submitting the prompt or copying the selected text. It
starts OMP if needed. `:'<,'>OmpReference` accepts an explicit line range;
`:OmpReference` on its own references the current line. OMP reads the file
from disk, so save unsaved edits if you want it to see them.

Use `:OmpReviewOpen` when another quickfix list is active. `:OmpAcceptFile`,
`:OmpRejectFile`, `:OmpAcceptAll` and `:OmpRejectAll` operate on pending changes.
Horizontal review quickfix windows grow and shrink with the list, up to 10
rows by default. Set `review.quickfix.size` to change this cap; additional
entries remain scrollable. For `left` or `right`, `size` sets the window width.
`omp.status()` reports file, hunk and issue counts. Set a mapping to `false` to disable it.
Each actionable hunk shows its configured review shortcuts in a virtual line:
accept, reject, reject with reason, and previous/next hunk. Disabled mappings
are omitted, and the hint disappears when the hunk is resolved.
Review stores local snapshots under `stdpath("state")/omp-review`. On restore,
a changed file is marked informational without disabling review on other
files. Unattributed writes can be inspected and dismissed, but not rejected.
Accept changes only review state. Reject reverts attributable agent changes
against the current disk revision, and sends excerpts to the agent unless
`review.feedback = false`.

With review enabled, successful workspace saves notify the connected agent
to re-read the files before editing. OMP batches saves over 250 ms and sends
relative paths only, not contents. The note arrives during active work or on
the next turn if the agent is idle. It cannot stop a write already in progress.

### Unsaved edits and agent writes

If the agent writes to a file with unsaved edits, OMP compares the buffer
and disk against the last shared version. It merges independent edits into
the buffer without saving. If edits overlap, or no trustworthy base is
available, OMP shows an inline **Write conflict** instead.

On a conflict, use `:OmpConflictKeep` to keep your text or
`:OmpConflictUseDisk` to take the disk text. Taking the disk text does not
accept the agent change in review. You can also edit the buffer yourself
and run `:OmpConflictManual` to confirm the entire result.

Use `:OmpConflictWrite` to save a reconciled buffer without Neovim's
additional external-change prompt, or use `:write` and confirm when
prompted. OMP checks the reviewed disk revision before writing. A new
disk revision can invalidate prior choices. Commands that bypass Neovim's
write hooks, and external processes that write without coordination, are
not covered by the guard.

A verified ordinary save also preserves pending review across independent
edits. Review actions that would write the file wait for unsaved edits to
be resolved and saved. Overlapping user edits cannot be rejected as agent
changes; safe, independent agent hunks remain available.

## Agent Behavior

This plugin adds your active file path to each prompt you send as hidden background context — no extra setup required.

If you want to further tune how your agent handles this (or any other injected context), you
can add your own rule to `~/.omp/agent/AGENTS.md`, but it's optional.

## Under the Hood

The project is split into two halves:

1. **The Neovim Plugin (`lua/omp`):** A lightweight Lua script that hooks into `BufEnter`, `CursorMoved`, and `CursorHold` events. It actively tracks your focused file and broadcasts it via non-blocking `libuv` pipes to matching OMP sockets in `$XDG_RUNTIME_DIR/omp-nvim-sockets` (Linux) or the system temp directory (macOS).
2. **The OMP Extension (`src/extension.ts`):** A native OMP extension that boots up alongside your terminal. It establishes a Unix domain socket and caches its location so Neovim can find it. When you send a prompt, it attaches your active file as a hidden note right after it.

The file-change subsystem is separate from terminal and context integration:
`document.lua` owns revision-bound review decisions; `merge.lua` computes
three-way changes without I/O; `review.lua` coordinates the Neovim adapters
and the extension. Verified save observations carry revision hashes for
correlation. The separate batched agent note contains relative paths only.
Filesystem observations alone are not proof of authorship.

Run `:checkhealth omp` inside Neovim to verify the integration is working correctly.

## Development

The OMP extension is written in TypeScript and runs natively on OMP's Bun engine without requiring compilation. Any changes to `src/extension.ts` will take effect the next time you boot or `/reload` an OMP instance. Changes to `lua/omp/init.lua` take effect when Neovim is restarted.
