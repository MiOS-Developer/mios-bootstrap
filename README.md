<!-- AI-hint: Product overview for the MiOS bootstrap and operator-profile layer.
     AI-related: etc/mios/profile.toml, field/MiOS-Field.sh, field/MiOS-Field.ps1, installation/mios-install.sh -->

# MiOS Bootstrap

**The installer and configuration front door to [MiOS](https://github.com/MiOS-Developer/MiOS).**

MiOS Bootstrap prepares systems for MiOS, a rebuildable Fedora-based workstation and local agentic operating system. It brings host provisioning, operator configuration and deployment tooling together in one entry point.

## What it provides

- **Windows bootstrap** — host preparation and the MiOS-DEV environment for running the MiOS build pipeline.
- **Fedora installation** — provisioning of compatible Linux hosts, including bootc-managed systems.
- **MiOS Field** — a unified Windows and Linux launcher for staging, installation, live media, flashing and verification.
- **Operator profiles** — layered TOML configuration for identity, locale, authentication preferences and system settings, with vendor, host and user overrides.

The MiOS system image, desktop, services and runtime configuration are owned by the [MiOS system repository](https://github.com/MiOS-Developer/MiOS). This repository provides the entry point and operator-facing configuration.

## Get started

**Windows (Run dialog or PowerShell)**

```powershell
powershell -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/Get-MiOS.ps1 | iex"
```

**Fedora Linux**

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/MiOS-Developer/mios-bootstrap/main/install.sh)"
```

These commands start system provisioning. Review the entry scripts ([Windows](Get-MiOS.ps1) / [Linux](install.sh)) and installation requirements first.

## Resources

- [Installation guide](usr/share/doc/mios-bootstrap/guides/bootstrap_install.md)
- [Operator profile](etc/mios/profile.toml)
- [MiOS Field](field/)

## License

[MIT](LICENSE).
