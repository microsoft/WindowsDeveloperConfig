-- Minimal nvim config for terminal-only coding.
-- Managed by dev-profile.ps1 dotfiles stage (only written if absent).
-- No plugins: use :Lazy or :Packer if you want more; this keeps startup fast.

vim.g.mapleader = " "
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.wrap = false
vim.opt.tabstop = 4
vim.opt.shiftwidth = 4
vim.opt.expandtab = true
vim.opt.smartindent = true
vim.opt.ignorecase = true
vim.opt.smartcase = true
vim.opt.hlsearch = true
vim.opt.termguicolors = true
vim.opt.scrolloff = 8
vim.opt.clipboard = "unnamedplus"
vim.opt.signcolumn = "yes"
vim.opt.splitright = true
vim.opt.splitbelow = true

-- Navigation
vim.keymap.set("n", "<C-h>", "<C-w>h")
vim.keymap.set("n", "<C-j>", "<C-w>j")
vim.keymap.set("n", "<C-k>", "<C-w>k")
vim.keymap.set("n", "<C-l>", "<C-w>l")
vim.keymap.set("n", "<leader>w", "<cmd>write<cr>")
vim.keymap.set("n", "<leader>q", "<cmd>quit<cr>")
vim.keymap.set("n", "<leader>h", "<cmd>nohlsearch<cr>")

-- LSP (if servers installed: nvim-lspconfig not required for builtins)
vim.lsp.enable("lua_ls", "pyright", "gopls", "ts_ls")

-- Colors: terminal default with a readable scheme
vim.cmd.colorscheme("evening")
