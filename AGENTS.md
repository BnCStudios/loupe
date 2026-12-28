# Agents

This file only points. The code, the build steps and the READMEs say the rest, so look there.

## Find

- Modules, programs, tests and build steps: `zig build audit-map`
- The library, from `src/root.zig`, and how to use it: [`README.md`](README.md)
- The JavaScript and Python clients of `loupe --pipe`: [`clients/js`](clients/js/README.md), [`clients/python`](clients/python/README.md)
- The MCP server, a package with its own build: [`mcp`](mcp/README.md)
- Why a file is not Zig: [`non_zig_allow.zon`](non_zig_allow.zon). A new one needs an entry with its reason.

## Check

- Which files must and must not be in the repo: `zig build audit-boundaries`
- All checks that need no browser: `zig build audit`
- Unit tests: `zig build test`, and one of them with `-Dtest-filter=NAME`
- Tests with a Chromium, which `CHROME` can name: `zig build test-browser`
- The clients: "Tests" in [`clients/js`](clients/js/README.md#tests), "Work on it" in [`clients/python`](clients/python/README.md#work-on-it)
- The MCP server: `zig build test` and `zig build test-browser` in `mcp`
- What CI runs: [`.github/workflows/ci.yml`](.github/workflows/ci.yml)
- What runs before a commit and a push: [`.githooks`](.githooks), on with `git config core.hooksPath .githooks`
- How to report a vulnerability: [`SECURITY.md`](SECURITY.md)
