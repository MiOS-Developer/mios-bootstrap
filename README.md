<!-- AI-hint: Product overview for the MiOS bootstrap and operator-profile layer.
     AI-related: etc/mios/profile.toml, field/MiOS-Field.sh, field/MiOS-Field.ps1, installation/mios-install.sh -->

# MiOS Bootstrap

**The installer and operator-configuration front door to [MiOS](https://github.com/MiOS-Developer/MiOS).**

MiOS is a rebuildable Fedora-based workstation and local agentic operating system. Its bootc/OCI image brings the operating system, native desktop, system services and local AI stack together. MiOS Bootstrap is the companion project that prepares a compatible Windows or Linux host, captures operator preferences, stages deployment resources and hands off to the MiOS build and installation system.

The installer makes the same system approachable from a physical machine, a development environment or prepared media, without requiring the operator to maintain a separate set of system packages for each entry point.

## What it provides

| Component | Purpose |
| --- | --- |
| **Windows bootstrap** | Host prerequisites, Windows integration and the MiOS-DEV build environment. |
| **Linux installation** | A canonical installer for Fedora-based hosts, with bootc and filesystem-overlay deployment modes. |
| **MiOS Field** | A unified launcher for staging, installation, build, update, offline provisioning, live media, flashing and verification. |
| **Operator profiles** | Layered TOML configuration for identity, locale, authentication preferences, desktop settings and image selection. |
| **Development environments** | A checked-in MiOS devcontainer and shared developer tooling for compatible local and hosted development sessions. |

## How the projects fit together

~~~text
Operator
  │
  ├── MiOS Bootstrap ── host preparation & configuration
  │      ├── Windows → MiOS-DEV
  │      ├── Linux → canonical installer
  │      └── MiOS Field → target-specific deployment
  │
  └── MiOS system repository ── build inputs & filesystem overlay
         └── bootc/OCI image and supported deployment formats
~~~

[MiOS](https://github.com/MiOS-Developer/MiOS) owns the system image, packages, native desktop, runtime services and canonical system configuration. Bootstrap owns the user-facing entry points and operator profile layer. MiOS-DEV is the Linux build environment; preparing a Windows host is distinct from building and activating an image inside that environment.

## Get started

Installation changes the selected host. Review the entry scripts and [installation guide](usr/share/doc/mios-bootstrap/guides/bootstrap_install.md), back up existing data and select the intended target before starting.

### Windows

From the Windows Run dialog or PowerShell on a supported Windows host:

~~~powershell
powershell -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/Get-MiOS.ps1 | iex"
~~~

[`Get-MiOS.ps1`](Get-MiOS.ps1) is the canonical Windows entry point. It checks prerequisites, uses the original operator token for user-level setup, requests elevation for machine preparation, refreshes the bootstrap checkout while preserving local modifications, and hands the selected installation mode to the bootstrap pipeline.

For explicit stage selection, use a local checkout:

~~~powershell
git clone https://github.com/MiOS-Developer/mios-bootstrap.git
Set-Location mios-bootstrap

.\Get-MiOS.ps1 -BootstrapOnly
# Or, on a provisioned builder:
.\Get-MiOS.ps1 -BuildOnly
# For the complete bootstrap and build pipeline instead:
.\Get-MiOS.ps1 -FullBuild
~~~

The stage switches are alternatives, not a sequence. A normal launch uses the layered configuration's selected installation mode. An existing MiOS-DEV environment should be preserved; do not assume a bootstrap run is a reset or that it must recreate the system.

### Fedora Linux

The canonical entry point supports a fetched shell script:

~~~bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/install.sh)"
~~~

For a reviewable checkout before installing:

~~~bash
git clone https://github.com/MiOS-Developer/mios-bootstrap.git
cd mios-bootstrap
# Review the selected configuration and entry script, then:
sudo bash install.sh
~~~

The Linux entry resolves the bootstrap checkout, validates its required files and delegates to MiOS Field's installer. The selected host and installation mode determine the underlying deployment path. `build-mios.sh` is a checkout-relative compatibility entry point, not the stand-alone fetched installer.

### MiOS Field

[MiOS Field](field/) provides corresponding entry points on Linux/WSL and Windows:

~~~bash
# From a bootstrap checkout, open the Linux Field menu.
bash field/MiOS-Field.sh ""
~~~

~~~powershell
# From a bootstrap checkout, open the Windows Field menu.
.\field\MiOS-Field.ps1
~~~

The unified launcher supports operations such as:

| Verb | Purpose |
| --- | --- |
| `stage` | Prepare or download deployment artifacts. |
| `install` | Deploy to the selected supported target. |
| `build` / `update` | Build from source or refresh an installation. |
| `live` / `flash` | Prepare live media or write an explicitly selected device. |
| `provision` / `verify` | Provision offline resources or verify artifacts. |
| `wsl` / `import` | Import a WSL distribution (Windows entry point). |
| `manual` | Open the associated manual surface. |

Deployment targets and flags are defined in the shared [installer dispatcher](installation/README.md). On Linux, the dispatcher also provides a dry-run mode for resolving its command without performing the installation:

~~~bash
bash installation/mios-install.sh flash --dry-run
~~~

A dry run is not a completed flash or hardware test. Always verify artifact provenance and target identity before writing media.

## Operator configuration

Use the checked-in [operator profile](etc/mios/profile.toml) for the bootstrap-specific identity and preference layer, alongside the [system configuration reference](mios.toml).

The MiOS profile model resolves defaults from three layers, highest precedence first:

1. `~/.config/mios/profile.toml` — per-user preferences.
2. `/etc/mios/profile.toml` — host preferences.
3. `/usr/share/mios/profile.toml` — vendor defaults from the system image.

The template includes account identity, timezone, keyboard layout, SSH-key policy, desktop preferences, the image reference and bootstrap mode. The default image reference is `ghcr.io/mios-dev/mios:latest`; change it through the applicable operator configuration when selecting a different release. Keep credentials out of checked-in configuration and use the installer’s supported interactive credential handling.

The local AI endpoint is an operator setting used by the MiOS inference surface. The [system prompt](system-prompt.md) points to the canonical system prompt owned by MiOS; it is not a separate inference engine.

## Development environments

Open this project's [devcontainer configuration](.devcontainer/devcontainer.json) using a compatible devcontainer host. It uses the MiOS development environment and the repository's existing lifecycle configuration.

For the hosted Claude Code cloud environment, the shared [Dev Loop environment guide](https://github.com/MiOS-Developer/-dev-loop/blob/main/skills/dev-loop/references/environment.md) documents the current setup. The canonical setup script is provided by [-dev-loop](https://github.com/MiOS-Developer/-dev-loop), rather than duplicated here.

A hosted setup script can clone the Dev Loop tooling and invoke the shared Fedora setup:

~~~bash
#!/usr/bin/env bash
set -e
export FEDORA_DEVCONTAINER_REPO=https://github.com/MiOS-Developer/MiOS
export FEDORA_DEVCONTAINER_FILE=.devcontainer/Containerfile
if [ -d /opt/dev-loop/.git ]; then
  git -C /opt/dev-loop pull --ff-only
else
  git clone --depth 1 https://github.com/MiOS-Developer/-dev-loop.git /opt/dev-loop
fi
bash /opt/dev-loop/skills/dev-loop/scripts/env/cloud-fedora-setup.sh
~~~

Follow the environment guide for platform setup, runtime prerequisites and how to set the persistent `CLAUDE_CODE_PLUGIN_DIRS=/opt/dev-loop` environment variable where supported. The hosted session is a development environment, not a deployed bare-metal system.

## Repository guide

| Path | Responsibility |
| --- | --- |
| [`Get-MiOS.ps1`](Get-MiOS.ps1) | Windows bootstrap entry point |
| [`install.sh`](install.sh) | Linux canonical entry point |
| [`bootstrap.ps1`](bootstrap.ps1) / [`bootstrap.sh`](bootstrap.sh) | Bootstrap stage and compatibility entry points |
| [`field/`](field/) | MiOS Field launchers and target adapters |
| [`installation/`](installation/) | Shared provisioning and deployment dispatcher |
| [`etc/mios/profile.toml`](etc/mios/profile.toml) | Operator profile template |
| [`mios.toml`](mios.toml) | MiOS configuration reference |
| [`.devcontainer/`](.devcontainer/) | Development environment configuration |

## Documentation and licence

- [Installation guide](usr/share/doc/mios-bootstrap/guides/bootstrap_install.md)
- [Unified installer reference](installation/README.md)
- [MiOS system](https://github.com/MiOS-Developer/MiOS)
- [Dev Loop environment integration](https://github.com/MiOS-Developer/-dev-loop/blob/main/skills/dev-loop/references/environment.md)

Maintained by MiOS-DEV. Distributed under the [MIT License](LICENSE).
