return {
  "stevearc/conform.nvim",
  opts = function(_, opts)
    opts.formatters = opts.formatters or {}

    opts.formatters.syntax_tree = {
      command = "bundle",
      args = { "exec", "stree", "format" },
      stdin = true,
      cwd = require("conform.util").root_file({ ".streerc" }),
      require_cwd = true,
    }

    opts.formatters_by_ft.ruby = function(bufnr)
      local filename = vim.api.nvim_buf_get_name(bufnr)

      local config = vim.fs.find(".streerc", {
        path = vim.fs.dirname(filename),
        upward = true,
      })[1]

      if not config then
        return { "prettier" }
      end

      local relative = vim.fs.relpath(vim.fs.dirname(config), filename)

      local excluded = {
        ["db/schema.rb"] = true,
        ["db/queue_schema.rb"] = true,
        ["db/cache_schema.rb"] = true,
        ["db/cable_schema.rb"] = true,
      }

      if relative and excluded[relative] then
        return { lsp_format = "never" }
      end

      return { "syntax_tree", lsp_format = "never" }
    end

    for _, ft in ipairs({
      "javascript",
      "javascriptreact",
      "typescript",
      "typescriptreact",
      "json",
      "jsonc",
      "css",
      "scss",
      "less",
      "html",
      "vue",
      "svelte",
      "handlebars",
      "graphql",
      "markdown",
      "yaml",
    }) do
      local formatters = opts.formatters_by_ft[ft] or { "prettier" }
      opts.formatters_by_ft[ft] = function(bufnr)
        return require("config.vite_plus").root(bufnr) and { name = "oxfmt" } or formatters
      end
    end
  end,
}
