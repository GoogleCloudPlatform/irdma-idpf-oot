# HPN Toolkit Setup Script

`setup_hpntoolkit.sh` configures Google Cloud Artifact Registry (APT/YUM) access
for the HPN Toolkit repository (`hpn-toolkit-prod`, location `us`) and installs
or updates the `idpf` and `irdma` kernel drivers and `rdma-core` userspace
libraries on Google Compute Engine VMs.

## Supported Distributions

| Distribution | Architectures |
| :--- | :--- |
| Rocky Linux 8, 9, 10 | `x86_64`, `aarch64` |
| Ubuntu 22.04, 24.04, 26.04 | `x86_64`, `aarch64` |
| Debian 10 | `x86_64` |
| Debian 11, 12, 13 | `x86_64`, `aarch64` |

## Quick Start

Download the script:

```bash
curl -fsSL https://raw.githubusercontent.com/GoogleCloudPlatform/irdma-idpf-oot/main/hpn-toolkit/setup_hpntoolkit.sh -o setup_hpntoolkit.sh
chmod +x setup_hpntoolkit.sh
```

Configure Artifact Registry access and install HPN Toolkit packages:

```bash
sudo ./setup_hpntoolkit.sh
```

If `idpf-dkms` is installed or updated, reboot the VM (`sudo reboot`) to
activate the updated drivers.

### Common Usage Modes

- **Configure repository access only (no package installation):**
  ```bash
  sudo ./setup_hpntoolkit.sh --repo-only
  ```
- **DOCA-OFED coexistence mode (preserves DOCA `libibverbs` and installs `ibverbs-providers-irdma-doca`; also auto-detected):**
  ```bash
  sudo ./setup_hpntoolkit.sh --install --doca-compat
  ```
- **Pin kernel drivers and `rdma-core` versions independently:**
  ```bash
  sudo ./setup_hpntoolkit.sh --driver-version=2.10.0-1 --rdmacore-version=64.0-1
  ```
- **Preview planned actions without modifying the system:**
  ```bash
  ./setup_hpntoolkit.sh --distro=ubuntu-2404 --dry-run
  ```

## Options

| Flag | Description |
| :--- | :--- |
| `--distro <os-suffix>` | Override detected distro (e.g., `rocky-linux-9`, `ubuntu-2404`, `debian-12`). |
| `--arch <x86_64\|aarch64>` | Override detected CPU architecture. |
| `--os-release <path>` | Path to `os-release` file (default: `/etc/os-release`). |
| `--install` | Install/update HPN Toolkit packages (default). |
| `--repo-only`, `--no-install` | Only configure Artifact Registry repos and refresh metadata. |
| `--components <list>` | Comma-separated components: `idpf,irdma,rdmacore` (default: all). |
| `--skip-idpf` / `--no-skip-idpf` | Skip or force `idpf-dkms` (auto-skipped on kernels >= 6.18 or `CONFIG_IDPF=y`). |
| `--doca-compat` / `--no-doca-compat` | Enable or disable DOCA-OFED coexistence mode (auto-detected by default). |
| `--driver-version <ver>` | Pin `idpf`/`irdma` kernel driver version (exact or prefix, e.g. `2.10.0-1`). |
| `--rdmacore-version <ver>` | Pin `rdma-core` / DOCA provider version (exact or prefix, e.g. `64.0-1`). |
| `--version <ver>` | Pin package version when `--components` selects only kernel drivers or only `rdmacore` (exact or prefix). |
| `--dry-run` | Print planned actions without modifying the system. |
| `-h`, `--help` | Show help message and exit. |

## Repository Signature Verification

For APT repositories, Artifact Registry metadata is verified using Google Cloud's
Artifact Registry signing key (`https://us-apt.pkg.dev/doc/repo-signing-key.gpg`),
fetched over HTTPS (requires `curl` or `wget`), installed at
`/usr/share/keyrings/hpn-toolkit-ar.gpg`, and referenced via `[signed-by=...]`.
For YUM/DNF repositories, `repo_gpgcheck=0` is used over HTTPS per Google Cloud
Artifact Registry RPM repository configuration guidance (YUM `repo_gpgcheck=1` is
not supported by Artifact Registry and fails on Rocky Linux 10).

## License

`setup_hpntoolkit.sh` is licensed under the Apache License, Version 2.0
(`SPDX-License-Identifier: Apache-2.0`). See [LICENSE](LICENSE) for the full
license text.
