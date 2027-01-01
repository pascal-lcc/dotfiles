local M = {}

function M.setup()
  vim.o.termguicolors = true

  -- 若終端不支援 truecolor，退回內建最暗配色避免破圖
  if vim.env.COLORTERM ~= "truecolor" and vim.env.COLORTERM ~= "24bit" then
    pcall(vim.cmd.colorscheme, "habamax")
    return
  end

  vim.cmd("hi clear")
  if vim.fn.exists("syntax_on") == 1 then
    vim.cmd("syntax reset")
  end
  vim.g.colors_name = "tokyonight-night-light"

  local c = {
    bg = "#1a1b26",
    bg_dark = "#16161e",
    bg_hl = "#292e42",
    fg = "#c0caf5",
    fg_dark = "#a9b1d6",
    comment = "#565f89",
    blue = "#7aa2f7",
    cyan = "#7dcfff",
    green = "#9ece6a",
    orange = "#ff9e64",
    purple = "#bb9af7",
    red = "#f7768e",
    yellow = "#e0af68",
    border = "#15161e",
  }

  local hl = {
    Normal = { fg = c.fg, bg = c.bg },
    NormalFloat = { fg = c.fg, bg = c.bg_dark },
    FloatBorder = { fg = c.blue, bg = c.bg_dark },
    CursorLine = { bg = c.bg_hl },
    CursorLineNr = { fg = c.orange, bold = true },
    LineNr = { fg = c.comment },
    Visual = { bg = "#283457" },
    Search = { fg = c.bg_dark, bg = c.blue },
    IncSearch = { fg = c.bg_dark, bg = c.orange },
    StatusLine = { fg = c.fg_dark, bg = c.bg_dark },
    StatusLineNC = { fg = c.comment, bg = c.bg_dark },
    VertSplit = { fg = c.border },
    WinSeparator = { fg = c.border },
    Pmenu = { fg = c.fg, bg = c.bg_dark },
    PmenuSel = { fg = c.bg_dark, bg = c.blue },

    Comment = { fg = c.comment, italic = true },
    Constant = { fg = c.orange },
    String = { fg = c.green },
    Identifier = { fg = c.fg },
    Function = { fg = c.blue },
    Statement = { fg = c.purple },
    Keyword = { fg = c.purple },
    Type = { fg = c.cyan },
    Special = { fg = c.cyan },
    DiagnosticError = { fg = c.red },
    DiagnosticWarn = { fg = c.yellow },
    DiagnosticInfo = { fg = c.cyan },
    DiagnosticHint = { fg = c.blue },
  }

  for group, opts in pairs(hl) do
    vim.api.nvim_set_hl(0, group, opts)
  end
end

return M
