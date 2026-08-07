return {
	"olimorris/codecompanion.nvim",
	dependencies = {
		"nvim-lua/plenary.nvim",
		"nvim-treesitter/nvim-treesitter",
	},
	config = function()
		-- CodeCompanion parses its prompt-library frontmatter with the treesitter
		-- `yaml` parser; without it every builtin prompt (/fix, /explain, ...) is
		-- rejected. `yaml` is in treesitter's ensure_installed, but on the
		-- nvim-treesitter `main` branch a one-time install can be skipped, so
		-- ensure it here defensively.
		if not pcall(vim.treesitter.get_string_parser, "a: b", "yaml") then
			local ok_ts, ts = pcall(require, "nvim-treesitter")
			if ok_ts and type(ts.install) == "function" then
				ts.install({ "yaml" }) -- async on main branch; ready on next launch
			end
		end

		-- Inline uses the HTTP `openai` adapter, which needs OPENAI_API_KEY /
		-- OPENAI_API_BASE in the environment. When they are absent (nvim
		-- launched outside a dev shell), provision them from the Shopify LLM
		-- Gateway so inline works in any nvim regardless of shell startup
		-- order. (This provisioning previously lived in ccvim.lua, removed
		-- 2026-08-07.)
		if vim.env.OPENAI_API_KEY == nil or vim.env.OPENAI_API_KEY == "" then
			local key = vim.fn.system("devx llm-gateway print-token --key"):gsub("%s+", "")
			if key ~= "" then
				vim.env.OPENAI_API_KEY = key
				vim.env.OPENAI_API_BASE = "https://proxy.shopify.ai/v1"
			end
		end

		-- Chat adapter: CC_DEFAULT_ADAPTER wins when set (the machine flake sets
		-- it to "pi" only inside TermSage nvim panes). Unset -> codecompanion's
		-- built-in HTTP default, so this file is safe on machines without pi.
		local chat_adapter = os.getenv("CC_DEFAULT_ADAPTER")
		if chat_adapter == "" then
			chat_adapter = nil
		end

		require("codecompanion").setup({
			adapters = {
				acp = {
					-- Pi (the pi coding agent) over ACP, via the globally installed
					-- `pi-acp` bridge (spawns `pi --mode rpc`). Pi owns its
					-- provider/model/auth, so there is NO proxy plumbing and no secret
					-- read here (public-repo safe). CHAT ONLY -- inline stays HTTP.
					-- Requires pi-acp >= 0.0.33 (completes ACP turns on pi's
					-- `agent_settled`); bridge override: CC_PI_ACP_CMD.
					pi = function()
						local cmd = os.getenv("CC_PI_ACP_CMD")
						cmd = (cmd and cmd ~= "") and cmd or "pi-acp"
						return {
							name = "pi",
							formatted_name = "Pi",
							type = "acp",
							roles = { llm = "assistant", user = "user" },
							opts = { vision = true },
							commands = {
								default = { cmd },
							},
							defaults = {
								mcpServers = {},
								timeout = 20000,
							},
							parameters = {
								protocolVersion = 1,
								clientCapabilities = {
									fs = { readTextFile = true, writeTextFile = true },
								},
								clientInfo = {
									name = "CodeCompanion.nvim",
									version = "1.0.0",
								},
							},
							handlers = {
								setup = function(_self)
									return true
								end,
								-- Pi authenticates itself (pi config / `pi-acp --terminal-login`).
								auth = function(_self)
									return true
								end,
								form_messages = function(self, messages, capabilities)
									return require("codecompanion.adapters.acp.helpers").form_messages(
										self,
										messages,
										capabilities
									)
								end,
								on_exit = function(_self, _code) end,
							},
						}
					end,
				},
			},
			interactions = {
				chat = {
					adapter = chat_adapter,
					-- Auto-load the built-in "agent" tool group in HTTP chats so the
					-- assistant can edit files, not only describe changes. Irrelevant
					-- (and harmless) for ACP chats, where pi brings its own tools.
					tools = { opts = { default_tools = { "agent" } } },
				},
				-- Inline is HTTP-only (`adapter.type ~= "http"` bails). Pin it to the
				-- built-in openai adapter -- on this machine OPENAI_API_KEY /
				-- OPENAI_API_BASE are expected from the environment (LLM Gateway
				-- creds in dev shells) -- so an ACP chat default can never leak
				-- into inline.
				inline = { adapter = "openai" },
			},
		})
	end,
}
