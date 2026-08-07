-- rubydex.nvim — semantic Ruby code intelligence via the `rdx` CLI.
--
-- Backs Rubydex (https://github.com/Shopify/rubydex, Shopify's static
-- analysis toolkit for Ruby) through its one-shot command-line query
-- interface (`rdx query <CYPHER> --format json`, v0.3.0). Every request
-- spawns the CLI fresh, so each call cold-indexes the workspace — on a
-- large monorepo that is seconds; on small projects it is fast. Commands
-- are deliberate, user-invoked actions (no hover-on-idle), and results
-- land in the location/quickfix list so Enter jumps to file:line.
--
-- All queries were verified against the rubydex schema (labels:
-- Document/Definition/Declaration/Class/Module/Method/Constant/...;
-- relationships: DECLARES, DEFINES, CONTAINS, REFERENCES, HAS_PARENT,
-- HAS_DESCENDANT, OWNS, ...). Run `rdx query --schema` to refresh.
--
-- Config (setup opts):
--   cmd        string[]  command to run rdx  (default: { "devx", "rdx" })
--   root_dir   fn(buf)|string  project root; default: git root of the buffer
--   autocmd    boolean   set LSP-style keymaps on FileType ruby (default true)
--
-- Keymaps (normal mode, ft=ruby):
--   gd         declaration(s) of the name under the cursor
--   gr         constant references (files, resolved to lines via rg)
--   gI         descendants / implementations
--   K          hover: declaration details + source preview
--   <leader>cs file outline (declarations in the current file)
local M = {}

M.config = {
	cmd = { "devx", "rdx" },
	root_dir = nil,
	autocmd = true,
}

local bin = nil -- resolved executable path ("" = absent)

-- Resolve the rdx executable once. The CLI is `rdx query <CYPHER> [--format json]`
-- (v0.3.0+). On this machine it is provided by the World toolchain as `devx rdx`;
-- a plain `rdx` is a fallback when present.
local function resolve_bin()
	if bin == nil then
		local candidates = { M.config.cmd, { "rdx" } }
		local seen = {}
		for _, cand in ipairs(candidates) do
			local first = cand[1]
			if not seen[first] then
				seen[first] = true
				if vim.fn.executable(first) ~= 0 then
					local resolved = { first }
					for i = 2, #cand do
						resolved[#resolved + 1] = cand[i]
					end
					bin = resolved
					break
				end
			end
		end
		bin = bin or ""
	end
	return bin
end

-- Root directory for the given buffer: configured, else nearest `.git` parent
-- (falls back to the buffer's directory when no .git is found — rdx can index
-- a plain dir). Never fails.
local function root_for(bufnr)
	if M.config.root_dir then
		if type(M.config.root_dir) == "function" then
			return M.config.root_dir(bufnr)
		end
		return M.config.root_dir
	end
	local bufname = vim.api.nvim_buf_get_name(bufnr or 0)
	local fname = bufname ~= "" and bufname or vim.fn.getcwd()
	local root = vim.fs.root(vim.fs.dirname(fname), ".git")
	if root then
		return root
	end
	return vim.fs.dirname(fname) ~= "" and vim.fs.dirname(fname) or vim.fn.getcwd()
end

-- Normalize a file reference from a query result (may be `file:///abs/path`
-- or a bare /abs/path) into a filesystem path, or nil.
local function normalize_file(f)
	if not f or f == "" then
		return nil
	end
	if f:sub(1, 7) == "file://" then
		return f:sub(8)
	end
	return f
end

-- Escape `name` for use inside a single-quoted Cypher string literal.
local function cypher_str(s)
	s = tostring(s or "")
	return s:gsub([[\]], [[\\]]):gsub([[']], [[\']])
end

-- Extract the name under the cursor as a WORD (includes Foo::Bar#method),
-- trimmed of trailing non-name punctuation.
local function word_at_cursor()
	local w = vim.fn.expand("<cWORD>")
	w = w:gsub("[,.;:!?(){}%[%]%s]+$", "")
	return w
end

-- ---------------------------------------------------------------------------
-- Async CLI runner. Calls `cmd query '<cypher>' --format json` in `cwd`,
-- decodes the JSON array, and invokes on_ok(rows) / on_err(msg).
-- Shows a transient "indexing…" message; rdx writes progress to stderr,
-- which we swallow.
--
-- Queries are serialized: at most one rdx process is in flight and later
-- requests queue. Each CLI call cold-indexes the workspace (seconds on a big
-- tree), so firing several at once would stack multi-second jobs — and
-- results from overlapping processes would interleave in the loclist. The
-- dispatcher drains the queue one at a time.
-- ---------------------------------------------------------------------------
local queue = {}
local running = false

local dispatch_next -- forward declaration; defined below run_query

local function run_query(cypher, on_ok, on_err, cwd)
	local c = resolve_bin()
	if c == "" then
		vim.notify("rubydex: `rdx` not found (install rubydex v0.3.0 or set opts.cmd)", vim.log.levels.WARN)
		return
	end
	table.insert(queue, { cypher = cypher, on_ok = on_ok, on_err = on_err, cwd = cwd })
	if not running then
		dispatch_next()
	end
end

dispatch_next = function()
	local job = table.remove(queue, 1)
	if not job then
		running = false
		return
	end
	running = true
	local root = job.cwd or root_for(0)
	vim.notify("rubydex: indexing " .. vim.fn.fnamemodify(root, ":t") .. " …", vim.log.levels.INFO)
	local cmd = { unpack(resolve_bin()) }
	table.insert(cmd, "query")
	table.insert(cmd, job.cypher)
	table.insert(cmd, "--format")
	table.insert(cmd, "json")
	vim.system(cmd, { cwd = root, text = true, stdout = "pipe", stderr = "pipe" }, function(proc)
		-- vim.system callbacks run in a fast-event context: UI calls (notify,
		-- setloclist, buffers, …) must be deferred to the main loop.
		vim.schedule(function()
			if proc.code ~= 0 then
				if job.on_err then
					job.on_err((proc.stderr or ""):gsub("%s+$", ""))
				end
			else
				local ok, data = pcall(vim.json.decode, proc.stdout or "[]")
				if not ok or type(data) ~= "table" then
					if job.on_err then
						job.on_err("rubydex: failed to parse CLI output")
					end
				elseif job.on_ok then
					job.on_ok(data)
				end
			end
			dispatch_next()
		end)
	end)
end

-- ---------------------------------------------------------------------------
-- Result → location list.
-- Each row: { filename, lnum=line, text=label, col? } — setloclist-compatible.
-- `file`/`line` fields are the definitions that declare a match; the schema
-- names them by alias in the query (e.g. `def.file`).
-- ---------------------------------------------------------------------------
local function rows_to_locations(rows, default_file)
	local out = {}
	for _, r in ipairs(rows) do
		local file = normalize_file(r.file or r.path) or (default_file or "")
		if file ~= "" then
			table.insert(out, {
				filename = file,
				lnum = tonumber(r.line) or 1,
				text = (r.name or r.label or "rubydex"),
			})
		end
	end
	return out
end

-- Open `locations` (setloclist format) in a location list for the current
-- window; jump to the first when `jump` is true, else open the list.
local function show_locations(locations, jump, title)
	if vim.tbl_isempty(locations) then
		vim.notify("rubydex: no results", vim.log.levels.INFO)
		return
	end
	-- setloclist needs items with a file path or bufnr; getloclist later
	-- returns `bufnr` in place of `filename` once the buffer is loaded.
	local raw = {}
	for _, loc in ipairs(locations) do
		local item = {
			filename = loc.filename,
			lnum = loc.lnum,
			text = loc.text,
			col = loc.col or 0,
		}
		if item.filename and item.filename ~= "" then
			item.bufnr = vim.fn.bufadd(item.filename)
		end
		raw[#raw + 1] = item
	end
	vim.fn.setloclist(0, raw, "r", title)
	if jump then
		local first = raw[1]
		if first.filename and first.filename ~= "" then
			vim.cmd("edit " .. vim.fn.fnameescape(first.filename))
		elseif first.bufnr then
			vim.api.nvim_win_set_buf(0, first.bufnr)
		end
		if first.lnum then
			vim.api.nvim_win_set_cursor(0, { first.lnum, first.col or 0 })
		end
	else
		vim.cmd("lopen 12")
	end
end

-- ---------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------

-- Declarations matching `name` (exact unqualified match first, fuzzy
-- fallback), each with its first defining location.
local function query_declarations(name, on_locations)
	local n = cypher_str(name)
	local cypher = string.format(
		"MATCH (d:Declaration)<-[:DECLARES]-(def:Definition) "
			.. "WHERE d.unqualified_name = '%s' RETURN d.name AS name, def.file AS file, def.line AS line LIMIT 100",
		n
	)
	run_query(cypher, function(rows)
		if not vim.tbl_isempty(rows) then
			on_locations(rows_to_locations(rows), rows)
			return
		end
		local fuzzy = string.format(
			"MATCH (d:Declaration)<-[:DECLARES]-(def:Definition) "
				.. "WHERE d.name CONTAINS '%s' RETURN d.name AS name, def.file AS file, def.line AS line LIMIT 100",
			n
		)
		run_query(fuzzy, function(frows)
			on_locations(rows_to_locations(frows), frows)
		end, nil, root_for(0))
	end, nil, root_for(0))
end

-- File outline: every declaration defined in the current buffer.
local function query_file_declarations(bufnr)
	local fname = vim.api.nvim_buf_get_name(bufnr or 0)
	local path = normalize_file(fname)
	local cypher = string.format(
		"MATCH (doc:Document)-[:DEFINES]->(def:Definition)-[:DECLARES]->(d:Declaration) "
			.. "WHERE doc.path = '%s' RETURN d.name AS name, def.line AS line",
		cypher_str(path)
	)
	run_query(cypher, function(rows)
		-- The outline query anchors on the current document, so rows carry no
		-- file field — fill it with the buffer's own path.
		show_locations(rows_to_locations(rows, fname), false, "rubydex: file outline")
	end)
end

-- Constant references: documents that reference the declaration. rdx models
-- this at document granularity (Document-[:REFERENCES]->Declaration), so we
-- resolve exact line numbers with rg over just those files — the semantic
-- file selection is rubydex's, rg only locates the text.
local function query_references(name)
	local n = cypher_str(name)
	local cypher = string.format(
		"MATCH (ref:Document)-[:REFERENCES]->(d:Declaration) "
			.. "WHERE d.name CONTAINS '%s' OR d.unqualified_name = '%s' RETURN DISTINCT ref.path AS path LIMIT 200",
		n,
		n
	)
	run_query(cypher, function(rows)
		local files = {}
		for _, r in ipairs(rows) do
			local p = normalize_file(r.path)
			if p then
				files[#files + 1] = p
			end
		end
		if vim.tbl_isempty(files) then
			vim.notify("rubydex: no references", vim.log.levels.INFO)
			return
		end
		-- rg available? (ripgrep ships with this config) — resolve lines.
		if vim.fn.executable("rg") == 1 then
			local lit = name:gsub("[%^%$%.%[%]%(%)%*%+%?%{%}%|\\]", "\\%0")
			local cmd = { "rg", "-n", "--max-count", "1", "--", lit }
			vim.list_extend(cmd, files)
			vim.system(cmd, { cwd = root_for(0), text = true }, function(proc)
				vim.schedule(function()
					if proc.code ~= 0 and proc.code ~= 1 then
						-- no matches in the files, or rg error — fall back to file rows
						local flocs = {}
						for _, p in ipairs(files) do
							flocs[#flocs + 1] = { filename = p, lnum = 1, text = name }
						end
						show_locations(flocs, false, "rubydex: references (file-level)")
						return
					end
					local locs = {}
					for line in (proc.stdout or ""):gmatch("[^\n]+") do
						local f, ln = line:match("^(.-):(%d+):")
						if f and ln then
							locs[#locs + 1] = { filename = f, lnum = tonumber(ln), text = name }
						end
					end
					if vim.tbl_isempty(locs) then
						local flocs = {}
						for _, p in ipairs(files) do
							flocs[#flocs + 1] = { filename = p, lnum = 1, text = name }
						end
						show_locations(flocs, false, "rubydex: references (file-level)")
					else
						show_locations(locs, false, "rubydex: references")
					end
				end)
			end)
		else
			local flocs = {}
			for _, p in ipairs(files) do
				flocs[#flocs + 1] = { filename = p, lnum = 1, text = name }
			end
			show_locations(flocs, false, "rubydex: references (file-level)")
		end
	end)
end

-- Descendants (transitive) of `name` — "implementations" in LSP terms.
-- HAS_DESCENDANT includes the node itself, so we exclude self-rows; the
-- child is matched against its defining Definition for a jump location.
local function query_descendants(name)
	local n = cypher_str(name)
	local cypher = string.format(
		"MATCH (d:Declaration)-[:HAS_DESCENDANT]->(child:Declaration)<-[:DECLARES]-(cdef:Definition) "
			.. "WHERE (d.unqualified_name = '%s' OR d.name = '%s') AND child.name <> d.name "
			.. "RETURN child.name AS name, cdef.file AS file, cdef.line AS line LIMIT 200",
		n,
		n
	)
	run_query(cypher, function(rows)
		show_locations(rows_to_locations(rows), false, "rubydex: descendants of " .. name)
	end)
end

-- Hover: declaration info + a source preview of the defining lines.
local function query_hover(name)
	local n = cypher_str(name)
	local cypher = string.format(
		"MATCH (d:Declaration)<-[:DECLARES]-(def:Definition) "
			.. "WHERE d.unqualified_name = '%s' OR d.name = '%s' "
			.. "RETURN d.name AS name, d.visibility AS visibility, def.file AS file, def.line AS line LIMIT 1",
		n,
		n
	)
	run_query(cypher, function(rows)
		if vim.tbl_isempty(rows) then
			vim.notify("rubydex: no declaration for '" .. name .. "'", vim.log.levels.INFO)
			return
		end
		local r = rows[1]
		local file = normalize_file(r.file)
		local line = tonumber(r.line) or 1
		local lines = {}
		if file and vim.fn.filereadable(file) == 1 then
			local start = math.max(line - 1, 1)
			local fin = line + 6
			local src = vim.fn.readfile(file, "", fin)
			for i = start, math.min(fin, #src) do
				local prefix = i == line and "▶" or " "
				lines[#lines + 1] = string.format("%s %d %s", prefix, i, src[i] or "")
			end
		end
		local txt = {
			r.name,
			"",
			"visibility: " .. tostring(r.visibility or "public"),
		}
		if file then
			txt[#txt + 1] = "file: " .. file .. ":" .. line
		end
		if #lines > 0 then
			txt[#txt + 1] = ""
			vim.list_extend(txt, lines)
		end
		local bufnr = vim.api.nvim_create_buf(false, true)
		local width = 0
		for _, l in ipairs(txt) do
			width = math.max(width, vim.fn.strdisplaywidth(l))
		end
		width = math.min(width + 2, 100)
		vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, txt)
		vim.api.nvim_buf_set_option(bufnr, "buftype", "nofile")
		vim.api.nvim_buf_set_option(bufnr, "bufhidden", "wipe")
		local win = vim.api.nvim_open_win(bufnr, false, {
			relative = "cursor",
			row = 1,
			col = 0,
			width = width,
			height = math.min(#txt + 1, 20),
			style = "minimal",
			border = "rounded",
		})
		vim.api.nvim_win_set_option(win, "wrap", false)
	end)
end

-- Codebase stats: label counts over the workspace.
local function query_stats()
	run_query("MATCH (d:Declaration) RETURN d.label AS label, count(*) AS n ORDER BY n DESC", function(rows)
		local lines = { "rubydex — workspace", "" }
		for _, r in ipairs(rows) do
			lines[#lines + 1] = string.format("%-20s %d", tostring(r.label or "?"), tonumber(r.n) or 0)
		end
		local bufnr = vim.api.nvim_create_buf(false, true)
		vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
		vim.api.nvim_buf_set_option(bufnr, "buftype", "nofile")
		vim.api.nvim_buf_set_option(bufnr, "bufhidden", "wipe")
		vim.api.nvim_buf_set_name(bufnr, "rubydex://stats")
		vim.api.nvim_win_set_buf(0, bufnr)
	end)
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------
function M.definition()
	local w = word_at_cursor()
	if w == "" then
		vim.notify("rubydex: no name under cursor", vim.log.levels.WARN)
		return
	end
	query_declarations(w, function(locs, rows)
		if #rows == 1 then
			show_locations(locs, true, "rubydex: definition")
		else
			show_locations(locs, false, "rubydex: definitions")
		end
	end)
end

function M.search(name)
	local target = name or vim.fn.input("rubydex search: ")
	if target == "" then
		return
	end
	query_declarations(target, function(locs)
		show_locations(locs, false, "rubydex: search " .. target)
	end)
end

function M.references()
	local w = word_at_cursor()
	if w == "" then
		vim.notify("rubydex: no name under cursor", vim.log.levels.WARN)
		return
	end
	query_references(w)
end

function M.implementations()
	local w = word_at_cursor()
	if w == "" then
		vim.notify("rubydex: no name under cursor", vim.log.levels.WARN)
		return
	end
	query_descendants(w)
end

function M.hover()
	local w = word_at_cursor()
	if w == "" then
		vim.notify("rubydex: no name under cursor", vim.log.levels.WARN)
		return
	end
	query_hover(w)
end

function M.file_outline()
	query_file_declarations(0)
end

function M.stats()
	query_stats()
end

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------
local function setup_keymaps()
	local ok_wh, wk = pcall(require, "which-key")
	local map = function(mode, lhs, rhs, desc)
		if ok_wh and wk.add then
			wk.add({ { mode = mode, lhs = lhs, rhs = rhs, desc = desc } })
		else
			vim.keymap.set(mode, lhs, rhs, { desc = desc })
		end
	end
	map("n", "gd", function()
		M.definition()
	end, "Rubydex: declaration")
	map("n", "gr", function()
		M.references()
	end, "Rubydex: references")
	map("n", "gI", function()
		M.implementations()
	end, "Rubydex: implementations")
	map("n", "K", function()
		M.hover()
	end, "Rubydex: hover")
	map("n", "<leader>cs", function()
		M.file_outline()
	end, "Rubydex: file outline")
end

function M.setup(opts)
	opts = opts or {}
	M.config = vim.tbl_deep_extend("force", M.config, opts)
	resolve_bin()

	vim.api.nvim_create_user_command("RubydexSearch", function(args)
		M.search(args.args ~= "" and args.args or nil)
	end, { nargs = "?" })
	vim.api.nvim_create_user_command("RubydexDefinition", function()
		M.definition()
	end, {})
	vim.api.nvim_create_user_command("RubydexReferences", function()
		M.references()
	end, {})
	vim.api.nvim_create_user_command("RubydexImplementations", function()
		M.implementations()
	end, {})
	vim.api.nvim_create_user_command("RubydexHover", function()
		M.hover()
	end, {})
	vim.api.nvim_create_user_command("RubydexFile", function()
		M.file_outline()
	end, {})
	vim.api.nvim_create_user_command("RubydexStats", function()
		M.stats()
	end, {})

	if M.config.autocmd then
		vim.api.nvim_create_autocmd("FileType", {
			pattern = "ruby",
			callback = function()
				setup_keymaps()
			end,
			group = vim.api.nvim_create_augroup("RubydexKeys", { clear = true }),
		})
	end
end

return M
