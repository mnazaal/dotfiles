local augroup = vim.api.nvim_create_augroup("UserConfig", {})

-- Return to the last edit position when opening files.
vim.api.nvim_create_autocmd("BufReadPost", {
  group = augroup,
  callback = function()
    local mark = vim.api.nvim_buf_get_mark(0, '"')
    local lcount = vim.api.nvim_buf_line_count(0)
    if mark[1] > 0 and mark[1] <= lcount then
      pcall(vim.api.nvim_win_set_cursor, 0, mark)
    end
  end,
})

-- Highlight yanked text briefly for visual feedback.
vim.api.nvim_create_autocmd("TextYankPost", {
  group = augroup,
  callback = function()
    -- hl_op is Neovim 0.13's name; an older nvim (Triton's) has only on_yank.
    local flash = vim.hl.hl_op or vim.hl.on_yank
    flash({ higroup = "IncSearch", timeout = 150 })
  end,
})

-- Prose filetypes: wrap and spell.
vim.api.nvim_create_autocmd("FileType", {
  group = augroup,
  pattern = { "gitcommit", "markdown", "text" },
  callback = function()
    vim.opt_local.wrap = true
    vim.opt_local.linebreak = true
    vim.opt_local.spell = true
  end,
})

-- Create directories when saving files.
vim.api.nvim_create_autocmd("BufWritePre", {
  group = augroup,
  callback = function()
    local dir = vim.fn.expand("<afile>:p:h")
    if vim.fn.isdirectory(dir) == 0 then
      vim.fn.mkdir(dir, "p")
    end
  end,
})
