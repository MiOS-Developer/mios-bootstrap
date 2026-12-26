# MiOS Bootstrap & Installation Guide

This guide contains the detailed bootstrap steps, self-development workflows, build phases, setup commands, and file layouts for the `mios-bootstrap` installation layer.

## 1. Day-0 — Windows entry

The Windows-side entry point prepares the host and hands off to the MiOS build environment. The OCI build itself belongs to the MiOS-DEV Linux pipeline.

~~~powershell
powershell -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/Get-MiOS.ps1 | iex"
~~~

The current [Get-MiOS.ps1](https://github.com/MiOS-Developer/mios-bootstrap/blob/main/Get-MiOS.ps1) entry point refreshes its source on a web launch and runs the fetched script in a child PowerShell process so exit codes do not terminate the operator's terminal. It:

1. Checks the host environment, Git and Podman prerequisites.
2. Keeps operator setup and MiOS-DEV in the original user token, requesting UAC elevation for fixed machine-preparation operations.
3. Refreshes a clean bootstrap checkout without deleting an existing checkout or overriding local modifications.
4. Preserves persistent installation state and existing WSL distributions; a normal bootstrap is not a full reset.
5. Prepares the Windows integration and MiOS-DEV environment according to the applicable configuration.
6. Hands the selected mode to the canonical bootstrap and build entry point.

With no explicit stage switch, the entry resolves `[bootstrap].windows_install_mode` in the layered configuration (the source fallback is `full`). On a local checkout, choose an explicit stage if required:

~~~powershell
git clone https://github.com/MiOS-Developer/mios-bootstrap.git
Set-Location mios-bootstrap
.\Get-MiOS.ps1 -BootstrapOnly
~~~

The alternatives are `-FullBuild` for bootstrap plus build and deployment, or `-BuildOnly` for an existing provisioned MiOS-DEV environment. These switches are mutually exclusive. Review the selected disk and host preparation settings before authorizing changes; do not treat installation as a blanket permission to erase or recreate existing state.

### MiOS-DEV handoff

The Windows launcher and terminal integration provide the operator entry surface. The Linux environment resolves the system configuration, source overlay and package/build operations. A provisioned MiOS-DEV shell exposes the appropriate MiOS commands for build, configuration and maintenance. Existing virtual machines, worktrees and operator changes must be preserved.

---

## 2. Day-N — Self-development loop

Once Day-0 has produced a booted MiOS host, the system can rebuild itself. This is the "self-replicating" half: editing `/` on a running MiOS box edits the source, and the next `bootc upgrade` bakes it. The loop runs inside MiOS-DEV (or any Fedora-bootc-capable host):

1. Boot any Fedora-based machine that can be installed to (or already inside MiOS-DEV)
2. `curl | bash` the bootstrap URL (or `irm | iex` on Windows)
3. Acknowledgements
4. **SSOT TOML/HTML prompt** — operator edits `mios.toml` via `mios.html` in a local browser (Epiphany via WSLg + wayland/mutter on Windows)
5. Save selections to overlay files
6. Overlay the local system with all MiOS packages + dependencies
7. Pull remaining repo files
8. Complete installations + overlays
9. **Develop directly inside MiOS-DEV.** Dev environment is OpenAI-API-compatible only and routes through `MIOS_AI_ENDPOINT`. Repo files materialized from every source.
10. Iterate, commit, push — **dual-push:** local Forgejo (`http://mios@localhost:3000/mios/mios.git`) AND/OR GitHub (`origin main`)
11. Push triggers CI/CD: Forgejo Runner OR GitHub Actions builds `MiOS(NON-DEV)`
12. Test deployments locally for ALL formats
13. Debug → repeat
14. Pull latest at MiOS-DEV's root (`git -C / pull`); re-overlay
15. Loop — back to step 2, now at Day-N+1

**`.git` IS `/` is the load-bearing premise.** Edits to `/` are edits to the source. The next boot IS the edit.

```bash
# Linux entry
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/install.sh)"
```

Each interactive prompt auto-accepts the resolved-from-`mios.toml` default after **90 seconds** idle. Override with `MIOS_PROMPT_TIMEOUT=` (seconds; `0` waits forever, `1` is the fastest unattended setting).

---

## 3. Build artifact matrix

The same OCI image is cut into deployment-shape outputs for ALL of — so a single immutable image lands on whatever substrate the operator runs:

* **Hyper-V** — `.vhdx` + `.ps1` launcher
* **WSL2/g** — `.tar` / `.vhdx` with WSLg windowing
* **QEMU** — `qcow2`
* **OCI image** — canonical bootc surface
* **Live-CD / Live-USB**
* **USB installer** — Anaconda / coreos-installer
* **RAW disk image** — `dd`-able

Build outputs land on `M:\` (the operator-chosen data partition by default per `env.defaults`), NEVER under `%LOCALAPPDATA%`.

---

## 4. Phase model (0..4)

This is the installer's view of the lifecycle; the OCI image it produces is then deployed by `bootc switch`/`upgrade` and reverted by `bootc rollback`.

| Phase | Owner | Purpose |
|---|---|---|
| Phase-0 | `mios-bootstrap` | Preflight, profile load (3-layer overlay), interactive identity capture |
| Phase-1 | `mios-bootstrap` | Total Root Merge — clone `mios.git` into `/`, overlay `etc/`, `usr/`, `var/` |
| Phase-2 | `mios` | Build — `dnf install` from `mios.toml [packages]` SSOT, OR `bootc switch ghcr.io/mios-dev/mios:latest` |
| Phase-3 | both | `systemd-sysusers` + `systemd-tmpfiles` + `daemon-reload` + services + per-user `~/.config/mios/{profile.toml,system-prompt.md}` staging |
| Phase-4 | `mios-bootstrap` | Reboot |

The 11-phase pipeline in `mios.git` (`mios-pipeline.{sh,ps1}`) is the finer-grained orchestrator that bootstrap calls into for Phase-2+. Inside Phase-2, numbered `automation/NN-name.sh` scripts run in numeric order; the prefix encodes dependency order. The scripts that stand up the AI plane (the inference lanes, the agent units, the pgvector schema) are just more numbered steps — the same mechanism that installs packages also stands up the brain.

---

## 5. Two Windows Terminal profiles

| Profile | `commandline` | Notes |
|---|---|---|
| **MiOS** | `pwsh.exe` → MiOS PS profile body (dashboard + `mios <verb>` dispatcher) | Verbs: `dash`, `config`, `update`, `pull`, `help` → Windows host; `build`, `dev` → pass through to dev VM via `wsl.exe`. |
| **MiOS-DEV** | `wsl.exe -d <BuilderDistro> --user <login>` | Direct dev-VM shell as the MiOS login: `[identity].username` through MiOS's identity guard, resolved by the installer (re-run it after changing the login). |

**Don't bind the MiOS profile to `wsl.exe` directly** — that hits `WSL_E_DISTRO_NOT_FOUND` when the distro name doesn't match. Distro names are locked: `MIOS_WSL_DISTRO=MiOS`, `MIOS_BUILDER_DISTRO=MiOS-DEV`. Podman derives `podman-MiOS-DEV` from these; renaming breaks `podman machine` discovery.

---

## 6. Setup commands

```powershell
# Windows — canonical irm|iex from Win+R
powershell -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/Get-MiOS.ps1 | iex"
```

```powershell
# After bootstrap, on the Windows host
mios dash      # dashboard
mios config    # open configurator HTML in a local browser
mios update    # pull latest mios.git + mios-bootstrap
mios build     # promote Downloads edits, SSH into MiOS-DEV, ignite build
mios dev       # drop into MiOS-DEV shell
mios help      # verb list
```

```bash
# Linux — canonical curl|bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/install.sh)"
```

---

## 7. Where things live (this repo)

| File | Purpose |
|---|---|
| `Get-MiOS.ps1` | Canonical Windows entry — `irm \| iex` target. |
| `install.{sh,ps1}` | Phase-0..4 orchestrator. |
| `bootstrap.{sh,ps1}` | Lower-level bootstrap primitives. |
| `build-mios.{sh,ps1}` | Checkout-relative compatibility entry; use `install.sh` for fetched shell installation. |
| `seed-merge.{sh,ps1}` | Total Root Merge primitive (Phase-1). |
| `etc/mios/profile.toml` | Host-layer profile overlay (TOML). |
| `etc/skel/.config/mios/{profile.toml,system-prompt.md}` | Per-user templates seeded into every uid≥1000 home. |
| `usr/share/mios/knowledge/*` | RAG knowledge graphs. |
| `mios.toml` | This repo's reference `mios.toml`. |
| `system-prompt.md` | Host-layer prompt redirector. |
| `image-versions.yml` | Not here: pinned upstream image digests live in mios.git (Renovate-managed, next to the Containerfile). |
| `llms.txt` | LLM ingest index. |

Not here: the deployed AI assets (`usr/share/mios/ai/` -- `system.md`, `models.json`,
`mcp.json`) are owned and shipped by `mios.git`, baked into the image.

---

## 8. What gets persisted on a deployed host

* `/etc/mios/install.env` — non-secret installation metadata (mode 0640)
* `/etc/mios/profile.toml` — user-edit overlay (writable; preserved across `bootc upgrade`)
* `/etc/mios/ai/system-prompt.md` — host AI prompt
* `~/.config/mios/profile.toml` (per user) — per-user overlay
* `~/.config/mios/system-prompt.md` (per user) — per-user AI prompt
* `~mios/.ssh/id_ed25519` — generated SSH key (mode 0600)
* `~mios/.git-credentials` — only if a GitHub PAT was provided (mode 0600)

Passwords are piped to `chpasswd` and **never written to disk in plaintext**.
