# Tag

Before taking action in this repo, read and follow `CLAUDE.md` and `docs/factory.md`. They are the single source of truth for repo conventions, build and verification commands, comment and docstring rules, decision gates, and the software factory workflow.

## Agent parity notes

- Skills live in `.claude/skills/` and are shared via `.agents/skills.json`.
- Safety hooks (`guard_main.py` and `guard_railway.py`) live in `.claude/hooks/` and are wrapped for Antigravity by `.agents/hooks.json` and `.agents/hooks/agy_guard.py`.
- For Linear issues, comments, statuses, and attachments, use `orca linear`. For Linear spec documents (MVP Tech Spec, MVP Product Spec, Costs & Guardrails), use the Linear MCP server when configured.
- This file, `CLAUDE.md`, `docs/factory.md`, `.claude/`, and `.agents/` belong to Sahil: propose changes first rather than editing them on your own.
