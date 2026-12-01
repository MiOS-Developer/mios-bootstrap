<!-- AI-hint: Thin redirector entry stub for mios-bootstrap — the interactive installer + user-editable layer of MiOS. Defers all agent identity and system rules to AGENTS.md -> /usr/share/mios/ai/system.md.
     AI-related: AGENTS.md, /usr/share/mios/ai/system.md, /etc/mios/ai/system-prompt.md, ~/.config/mios/system-prompt.md, /etc/mios/profile.toml, /usr/share/mios/profile.toml, MIOS_AI_ENDPOINT -->
# CLAUDE.md

> Canonical agent entry point: [`AGENTS.md`](AGENTS.md) → `/usr/share/mios/ai/system.md`.
> This stub defers all runtime identity, architecture, and workflow policy to `AGENTS.md` and records only the essential loading order, endpoint contract, and repo working rules.

## Loading order

1. Load `/usr/share/mios/ai/system.md` (vendor canonical, shipped in the image).
2. Apply `/etc/mios/ai/system-prompt.md` if present (host/admin override, deployed by bootstrap).
3. Apply `~/.config/mios/system-prompt.md` if present (per-user override, seeded from `etc/skel/`).

## Endpoint contract (Architectural Law 5)

Every agent and tool routes strictly through **`MIOS_AI_ENDPOINT`** using the OpenAI-API-compatible surface (`/v1/chat/completions`, `/v1/responses`, `/v1/embeddings`, `/v1/models`, function-calling, structured outputs, MCP via Responses API). No vendor-cloud URLs, no proprietary protocols, and no vendor-specific agent or dev-tool product names in any AI file.

## Repo working rules

- **Scope:** `mios-bootstrap.git` owns the interactive installer (Phase 0..4), user profile templates, and knowledge graphs; `mios.git` owns `usr/share/mios/ai/`, `Containerfile`, FHS overlay, systemd units, Quadlets, and kernel args. Never double-track paths across the two repos.
- **`cwd`:** `/` IS the deployed system root on a target host (`etc/` → `/etc/`, `usr/` → `/usr/`).
- **Confirm before:** `git push`, `bootc switch`, `bootc upgrade`, `dnf install`, `systemctl daemon-reload`, `rm -rf`, `git reset --hard`, `git clean -fd`, `wsl --unregister`, `podman machine rm`, `Remove-Partition`.
- **Deliverables:** complete replacement files only — no diffs, no `# ... rest unchanged ...` placeholders.
- **TOML-first:** lift operator-tunable values into `mios.toml` and read from the 3-layer overlay (`~/.config/mios/profile.toml` > `/etc/mios/profile.toml` > `/usr/share/mios/profile.toml`).
- **Persistence sanitization:** before writing to `/var/lib/mios/ai/memory/` or `/var/lib/mios/ai/scratch/`, strip vendor-specific names and chat metadata (`user-id`, `session-id`), reduce paths to FHS canonicals, and never persist secrets.
