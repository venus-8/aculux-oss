# Contributing

## Before you start

1. Open an issue first for non-trivial work (what / why / done-criterion).
2. Branch from current `main`: `<issue-number>-<short-kebab-description>`.
3. Commit with [Conventional Commits](https://www.conventionalcommits.org/) (example: `docs: …`, `fix: …`).
4. Open a PR that says `Closes #<issue>`.

## Build and check

```sh
swift build -c release
bun test scripts
```

## Rules

- No Python. Scripts are TypeScript on Bun, or Swift where the folder already has it.
- Tests must not take over the main screen, focus, mouse or keyboard. Test windows go to a virtual display the test creates; input stays in-process. A check that cannot be done that way is reported as not done.
- Do not write versions, build numbers or commit hashes into docs.

Security reports: [`SECURITY.md`](SECURITY.md).
