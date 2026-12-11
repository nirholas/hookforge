# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

39 Uniswap v4 hook contracts (Solidity, Foundry) for mechanisms other hooks do not cover, with a TypeScript SDK, an MCP server for coding agents and a 3D docs site. Unaudited.

- Homepage: https://hookforge.pages.dev/
- Source: https://github.com/nirholas/hookforge
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `contracts/`: Foundry project (`foundry.toml`: Solidity 0.8.26, EVM `cancun`). 39 hooks in `src/hooks`, shared bases in `src/base`, one test suite per hook in `test/`, deploy scripts in `script/`, deterministic addresses in `deployments/`.
- `packages/registry`: hook manifests (`hooks/*.json`). `packages/sdk`: TypeScript client. `packages/mcp`: MCP server.
- `apps/web`: the docs and 3D catalogue site (hookforge.pages.dev), built by `vite build` then `node build.mjs`.
- `tools/spinout`: generator that spins each hook out into its own repository. Those repos have hand fixes, so do not regenerate over them.
- `plugins/hookforge`, `.claude-plugin`: Claude Code plugin and marketplace entry.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/hookforge
npm install
```

Node must be `^22.20.0 || >=24.5.0`. The `@hookforge/*` packages are not on npm; build them from the clone.

## Commands

| Task | Command |
|---|---|
| contract build | `forge build --root contracts` |
| contract tests (703 tests, about 50 s) | `forge test --root contracts` |
| one hook's tests | `forge test --root contracts --match-path 'test/<Name>Hook.t.sol'` |
| lint contracts | `forge lint --root contracts` |
| rebuild manifests | `npm run build:registry` |
| build and test TypeScript packages | `npm run build` then `npm test` |

Run the matching command above before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Hook rules

- A hook's callbacks are fixed by the low 14 bits of its address, so changing `getHookPermissions()` changes the salt that must be mined.
- Every hook carries `@custom:prior-art` and `@custom:limitation` NatSpec; the manifests and the docs site are generated from it.
- The hooks are unaudited and none is deployed from this repository. Do not write "audited", "production" or "deployed" in docs unless the repository proves it.

## Conventions

- This is a monorepo (`workspaces` in `package.json`); run scripts from the root unless a package README says otherwise.
- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Commit messages follow Conventional Commits (`type(scope): summary`), matching the existing history.
- Read `CONTRIBUTING.md` before opening a pull request.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/hookforge/issues
- Questions and ideas: https://github.com/nirholas/hookforge/discussions
- Security issues: report privately at https://github.com/nirholas/hookforge/security/advisories/new, never in a public issue.
