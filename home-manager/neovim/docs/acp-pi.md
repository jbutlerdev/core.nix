# Pi ACP adapter — codecompanion.nvim ↔ pi

The codecompanion chat buffer hosts the pi coding agent in-editor via the
[Agent Client Protocol][acp]: `codecompanion.nvim` → `pi-acp` (Node bridge,
globally installed) → `pi --mode rpc`. Pi owns provider/model/auth, so the
config carries **no secrets** (no API keys, no proxy plumbing). The adapter
is **chat-only** — inline interaction stays HTTP (see Usage).

[acp]: https://agentclientprotocol.com/

## What it is

```
codecompanion chat buffer
  └─ spawns pi-acp (NDJSON over stdio; inherits nvim's env)
       └─ spawns pi --mode rpc --no-themes (inherits env)
            ├─ termsage-context → work-item context + orchestration tools
            └─ termsage-nvim   → 5 nvim_* tools (drives the hosting editor)
```

The bridge is `pi-acp` (svkozak/pi-acp); the adapter definition in
[`lua/plugins/codecompanion.lua`](../lua/plugins/codecompanion.lua) just
tells codecompanion which command to spawn (`pi-acp`, or
`$CC_PI_ACP_CMD`). pi does the actual work: models are advertised through
the ACP `configOptions` ("Model", "Thinking"), pi's provider/model selection
applies, and extension `select`/`confirm` dialogs surface as native ACP
permission prompts in the chat buffer.

## Install: pi-acp ≥ 0.0.33 (REQUIRED)

pi ≥ 0.80.4 splits `agent_end` (one low-level run; auto-retry/compaction may
follow) from `agent_settled` (nothing automatic remains). ACP requires every
`session/update` for a turn to precede the `session/prompt` response, so the
bridge must resolve turns on **`agent_settled`** — that is PR
[svkozak/pi-acp#79](https://github.com/svkozak/pi-acp/pull/79), first
shipped in **0.0.33**. The npm registry `latest` is still 0.0.32 (no settle
handling — turns complete early and pi keeps working invisibly), so install
0.0.33 from a source build:

```bash
# 1. Clone pinned at v0.0.33
git clone --branch v0.0.33 https://github.com/svkozak/pi-acp.git ~/src/github.com/svkozak/pi-acp
cd ~/src/github.com/svkozak/pi-acp && git describe --tags   # expect: v0.0.33

# 2. Install deps + build dist (no pnpm-lock.yaml in repo → flag required)
pnpm install --no-frozen-lockfile
pnpm build                                                  # tsup → dist/index.js
grep -c 'agent_settled' dist/index.js                       # expect: 2

# 3. Manual tarball (pnpm pack is broken here, see below)
rm -rf /tmp/pi-acp-stage && mkdir -p /tmp/pi-acp-stage/package
cp package.json README.md LICENSE /tmp/pi-acp-stage/package/
cp -r dist /tmp/pi-acp-stage/package/
tar czf /tmp/pi-acp-0.0.33.tgz -C /tmp/pi-acp-stage package

# 4. Global install
pnpm add -g /tmp/pi-acp-0.0.33.tgz
```

### Why the manual tarball

- `pnpm pack` fails on this machine: pi-acp's `prepack` script runs
  `npm run build`, and npm is globally shimmed off — any `npm` invocation
  errors. Build with `pnpm build` first, then assemble the tarball manually
  (step 3 above).
- `pnpm add -g github:svkozak/pi-acp#v0.0.33` also fails: pnpm git-deps
  need a `prepare` script and this package has none (only `build: tsup`),
  which trips the machine's `onlyBuiltDependencies` allowlist
  (`ERR_PNPM_GIT_DEP_PREPARE_NOT_ALLOWED`) — and even allowlisted it would
  produce no `dist/`.

### Upgrade path

Once npm `latest` ≥ 0.0.33 (with the settle fix), this simplifies to the
registry install; to upgrade a source-built 0.0.33, pull the checkout and
re-run steps 2–4, or:

```bash
pnpm rm -g pi-acp && pnpm add -g pi-acp
```

Verify the installed version and the settle guard:

```bash
node -p "require(\"$(pnpm root -g)/pi-acp/package.json\").version"          # 0.0.33
grep -c 'agent_settled' "$(pnpm root -g)/pi-acp/dist/index.js"              # 2
```

## Prerequisites

- **node + pi on nvim's PATH** — the bridge spawns `pi --mode rpc`, so both
  must be visible to the editor. Both are on the login PATH here (node
  v24.15.0 via the tec base_profile; pi 0.83.0 via nix).
- **treesitter `yaml` parser** — codecompanion parses its prompt-library
  frontmatter with it; without it every builtin prompt (`/fix`, `/explain`,
  …) is rejected. `yaml` is in treesitter's `ensure_installed` and
  [`lua/plugins/codecompanion.lua`](../lua/plugins/codecompanion.lua)
  also ensures it defensively.
- **pi authenticated** — pi owns auth; run `pi` once in a terminal so its
  provider login is in place. The bridge advertises a terminal-login method
  (`pi-acp --terminal-login`).

## Usage

- **Inside a TermSage nvim pane** the machine flake sets
  `CC_DEFAULT_ADAPTER=pi` (only when `TERMSAGE_WORK_ITEM_ID` is present), so
  `:CodeCompanionChat` defaults to the Pi adapter — the chat hosts the work
  item's agent.
- **Elsewhere** (plain nvim), `CC_DEFAULT_ADAPTER` is unset and chat keeps
  codecompanion's HTTP default; select the adapter explicitly with
  `:CodeCompanionChat adapter=pi` or the `ga` adapter picker in a chat
  buffer.
- **Inline** stays HTTP: `interactions.inline` is pinned to the built-in
  `openai` adapter (on this machine `OPENAI_API_KEY`/`OPENAI_API_BASE` are
  expected from the environment — LLM Gateway creds in dev shells), so an
  ACP chat default can never leak into inline.
- **Bridge override**: set `CC_PI_ACP_CMD` (absolute path or command on
  PATH) to use a different bridge command. The adapter honors it.

## TermSage integration

Because TermSage exports `TERMSAGE_*` into every pane PTY — including nvim
panes — the pi spawned by codecompanion inherits that env and auto-loads the
termsage-context and termsage-nvim extensions, making it a **work-item
agent**: it sees the work item's `[TermSage Context]` (issue, PRs, working
dir), gets the 17 orchestration tools (including dispatching to other panes
and collecting its own callbacks), and the 5 `nvim_*` tools, whose socket is
resolved at call time from `status.json` — i.e. the very nvim hosting the
chat.

- **Distinct session**: the ACP-hosted pi is a *separate pi session* from
  the work item's TUI Pi panes — separate conversation history, separate
  pane identity, same filesystem/git tree. The usual two-panes-one-tree
  coordination rules apply (don't edit the same files concurrently).
- **`:TermSageSend` targets the TUI Pi pane**, never the chat agent — the
  ACP pi is not a registered TermSage pane. Steering the chat agent happens
  through the chat buffer.
- **ask-tool caveat**: under RPC mode the `ask` extension's UI
  (`ctx.ui.custom`) returns immediately, so any `ask` instantly reports
  *cancelled* and the agent proceeds without an answer. Steer via chat
  replies instead — natural in a chat UI.

## Verification

From the repo root:

```bash
node home-manager/neovim/scripts/acp-smoke.mjs
```

The script runs the full ACP handshake against the installed bridge
(initialize → session/new → streamed prompt → a tool-use turn that writes
`/tmp/acp-smoke-target.txt` and asserts its contents) and a static settle
guard (`agent_settled` present in the installed dist when pi ≥ 0.80.4).
It must print `ok 1` … `ok 5` then `ACP SMOKE PASSED` and exit 0.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `FAIL: bridge command not found on PATH: pi-acp` | The bridge isn't installed or not on nvim's PATH. Install per above (`pnpm add -g` lands the shim in `$PNPM_HOME`, on the login PATH); or set `CC_PI_ACP_CMD` to an absolute path. |
| Turn completes early; pi keeps working after the chat returns | Installed pi-acp lacks the settle fix (registry 0.0.32). `node home-manager/neovim/scripts/acp-smoke.mjs` fails its settle guard with this exact message — install pi-acp ≥ 0.0.33 and rerun. |
| Chat opens but no models / authRequired | pi isn't authenticated. Run `pi` once in a terminal and complete its provider login, then retry. |
| Permission prompts appear in the chat | Expected: extension `select`/`confirm` dialogs map to ACP `session/request_permission` and are rendered by codecompanion's diff/permission UI (`accept`/`always`/`reject`). |
