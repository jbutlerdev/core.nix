-- rubydex.nvim — semantic Ruby code intelligence backed by Rubydex
-- (Shopify's static-analysis toolkit) via its `rdx` CLI.
--
-- No third-party plugin: this spec loads the local module (lua/rubydex/)
-- which shells out to `rdx query '<CYPHER>' --format json` (the v0.3.0+
-- toolchain CLI, invoked as `devx rdx` on this machine). This is the CLI
-- path, not the MCP server: each command is a deliberate one-shot query
-- that cold-indexes the project; results land in the location list.
--
-- LSP-shaped commands (ft=ruby):
--   gd  declaration(s) of the name under the cursor
--   gr  constant references
--   gI  descendants / implementations
--   K   hover (declaration details + source preview)
--   <leader>cs  file outline
-- Plus: :RubydexSearch <name>, :RubydexFile, :RubydexStats.
return {
	{
		-- lua/rubydex/init.lua is on the runtimepath already (the whole lua/
		-- tree is linked by xdg.configFile); lazy just needs a valid spec whose
		-- config triggers setup. Point dir at the module dir so lazy treats it
		-- as a local plugin, and suppress the auto main-require with an explicit
		-- config function (get_main would otherwise pick `init` and require it).
		dir = vim.fn.stdpath("config") .. "/lua/rubydex",
		name = "rubydex",
		lazy = true,
		event = "FileType ruby",
		config = function()
			require("rubydex").setup({})
		end,
	},
}
