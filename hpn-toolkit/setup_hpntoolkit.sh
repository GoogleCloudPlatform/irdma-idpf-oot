#!/bin/bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
#
# Utility script to configure Google Cloud Artifact Registry (AR) access and
# install HPN Toolkit drivers (idpf, irdma) and userspace libraries
# (rdma-core) on a GCE VM based on its Linux distribution.

set -euo pipefail

# ==============================================================================
# 1. Constants & Distribution Table
# ==============================================================================

readonly AR_PROJECT="hpn-toolkit-prod"
readonly AR_LOCATION="us"
readonly DEFAULT_COMPONENTS="idpf,irdma,rdmacore"

# Schema: os_suffix | os_family | os_major | pkg_manager | supported_arches | crb_repo | irdma_pkg | eol_spec
readonly DISTRO_TABLE=(
  "rocky-linux-8|rocky|8|yum|x86_64 aarch64|powertools|irdma|-"
  "rocky-linux-9|rocky|9|yum|x86_64 aarch64|crb|irdma|-"
  "rocky-linux-10|rocky|10|yum|x86_64 aarch64|crb|irdma|-"
  "ubuntu-2204|ubuntu|22|apt|x86_64 aarch64|-|irdma-dkms|-"
  "ubuntu-2404|ubuntu|24|apt|x86_64 aarch64|-|irdma-dkms|-"
  "ubuntu-2604|ubuntu|26|apt|x86_64 aarch64|-|irdma-dkms|-"
  "debian-10|debian|10|apt|x86_64|-|irdma-dkms|archive:buster:always"
  "debian-11|debian|11|apt|x86_64 aarch64|-|irdma-dkms|archive:bullseye:on-fail"
  "debian-12|debian|12|apt|x86_64 aarch64|-|irdma-dkms|-"
  "debian-13|debian|13|apt|x86_64 aarch64|-|irdma-dkms|-"
)

readonly APT_RDMA_PKGS=(
  rdma-core ibverbs-providers ibverbs-utils rdmacm-utils infiniband-diags
  libibverbs1 librdmacm1 libibumad3 libibmad5 libibnetdisc5
  libibverbs-dev librdmacm-dev libibumad-dev python3-pyverbs
)

readonly YUM_RDMA_PKGS=(
  rdma-core libibverbs libibverbs-utils librdmacm librdmacm-utils
  infiniband-diags libibumad iwpmd python3-pyverbs
)

DISTRO_OVERRIDE=""
ARCH_OVERRIDE=""
OS_RELEASE_PATH="${OS_RELEASE_FILE:-/etc/os-release}"
DO_INSTALL="true"
COMPONENTS_CSV="${DEFAULT_COMPONENTS}"
SKIP_IDPF="auto"
USE_INTREE_IDPF="false"
DOCA_COMPAT="auto"
PIN_VERSION=""
PIN_DRIVER_VERSION=""
PIN_RDMACORE_VERSION=""
DRY_RUN="false"
REBOOT_REQUIRED="false"
APT_AR_KEYRING="/usr/share/keyrings/hpn-toolkit-ar.gpg"
CLEANUP_PATHS=()
CLEANUP_TRAP_INSTALLED="false"

OS_SUFFIX=""
OS_MAJOR=""
PKG_MANAGER=""
SUPPORTED_ARCHES=""
CRB_REPO=""
IRDMA_PKG=""
EOL_SPEC=""
CPU_ARCH=""
AR_REPO=""
OS_REL_ID=""
OS_REL_VERSION_ID=""
PARSED_RPM_NAME=""
PARSED_RPM_ARCH=""
PARSED_RPM_EVR=""

# ==============================================================================
# 2. Logging & Execution Helpers
# ==============================================================================

log_info() { printf '[INFO] %s\n' "$*"; }
log_warn() { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

run_cmd() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] %s\n' "$*"
    return 0
  fi
  log_info "Running: $*"
  "$@"
}

write_file() {
  local dest_path="$1"
  local content="$2"
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] Write %s:\n%s\n' "${dest_path}" "${content}"
    return 0
  fi
  local parent_dir
  parent_dir=$(dirname "${dest_path}")
  mkdir -p "${parent_dir}"
  printf '%s\n' "${content}" > "${dest_path}"
  chmod 0644 "${dest_path}"
  log_info "Wrote ${dest_path}"
}

backup_file_once() {
  local src_path="$1"
  local bak_path="$2"
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] Back up %s to %s (if not already backed up)\n' "${src_path}" "${bak_path}"
    return 0
  fi
  if [[ -f "${src_path}" && ! -e "${bak_path}" ]]; then
    cp -a "${src_path}" "${bak_path}"
    log_info "Backed up ${src_path} to ${bak_path}"
  fi
}

escape_ere() {
  printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'
}

cleanup_temp_paths() {
  local path=""
  for path in "${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}"; do
    if [[ -n "${path}" && -e "${path}" ]]; then
      rm -rf -- "${path}"
    fi
  done
}

register_cleanup_path() {
  CLEANUP_PATHS+=("$1")
  if [[ "${CLEANUP_TRAP_INSTALLED}" != "true" ]]; then
    trap cleanup_temp_paths EXIT
    CLEANUP_TRAP_INSTALLED="true"
  fi
}

usage() {
  cat <<'EOF'
Usage: sudo ./setup_hpntoolkit.sh [OPTIONS]

Configures Google Cloud Artifact Registry (APT/YUM) repository access for
HPN Toolkit in project 'hpn-toolkit-prod' (location: 'us') based on the VM's
Linux distribution and architecture, and by default installs/updates HPN
Toolkit packages (prompting for a reboot if idpf-dkms is installed, or
reloading irdma live when idpf is skipped). Pass --repo-only (or --no-install)
to only configure repository access and refresh metadata.

Prerequisites:
  APT distributions (Ubuntu/Debian) require curl or wget to download the
  Artifact Registry GPG signing key over HTTPS.

Options:
  --distro <os-suffix>       Override detected distro (e.g., rocky-linux-9,
                             ubuntu-2404, debian-12).
  --arch <x86_64|aarch64>    Override detected CPU architecture.
  --os-release <path>        Path to os-release file (default: /etc/os-release).
  --install                  Install/update HPN Toolkit packages (default: true).
  --repo-only, --no-install  Only configure Artifact Registry repositories and
                             refresh metadata without installing packages.
  --components <list>        Comma-separated components: idpf,irdma,rdmacore
                             (default: idpf,irdma,rdmacore).
  --skip-idpf                Skip idpf-dkms (auto-enabled on kernels >= 6.18 or
                             when CONFIG_IDPF=y is built-in).
  --no-skip-idpf             Force idpf-dkms installation even on kernels >= 6.18
                             or when CONFIG_IDPF=y is detected.
  --doca-compat              Coexistence mode for DOCA-OFED VMs: preserve DOCA
                             libibverbs and install ibverbs-providers-irdma-doca
                             (auto-detected via installed DOCA libibverbs).
  --no-doca-compat           Disable DOCA coexistence mode.
  --driver-version <ver>     Pin idpf/irdma kernel driver version (exact or
                             prefix, e.g. 2.10.0-1).
  --rdmacore-version <ver>   Pin rdma-core / DOCA provider version (exact or
                             prefix, e.g. 64.0-1).
  --version <ver>            Pin package version when --components selects only
                             kernel drivers or only rdmacore (exact or prefix).
  --dry-run                  Print planned actions without modifying the system.
  -h, --help                 Show this help message and exit.

Examples:
  # 1. Default: Configure Prod AR repo access AND install HPN Toolkit packages
  sudo ./setup_hpntoolkit.sh

  # 2. Configure Prod AR repository access only (do not install packages yet)
  sudo ./setup_hpntoolkit.sh --repo-only

  # 3. Install with explicit DOCA-OFED coexistence mode on GPU VMs
  sudo ./setup_hpntoolkit.sh --install --doca-compat

  # 4. Pin kernel drivers and rdma-core independently
  sudo ./setup_hpntoolkit.sh --driver-version=2.10.0-1 --rdmacore-version=64.0-1

  # 5. Preview dry-run for a specific distro
  ./setup_hpntoolkit.sh --distro=ubuntu-2404 --dry-run
EOF
}

# ==============================================================================
# 3. CLI Parsing & Table-Driven Environment Detection
# ==============================================================================

parse_args() {
  while [[ $# -gt 0 ]]; do
    local arg="$1"
    case "${arg}" in
      --distro|--arch|--os-release|--components|--version|--driver-version|--rdmacore-version)
        if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
          log_error "Missing value for ${arg}"
          exit 1
        fi
        case "${arg}" in
          --distro) DISTRO_OVERRIDE="$2" ;;
          --arch) ARCH_OVERRIDE="$2" ;;
          --os-release) OS_RELEASE_PATH="$2" ;;
          --components) COMPONENTS_CSV="$2" ;;
          --version) PIN_VERSION="$2" ;;
          --driver-version) PIN_DRIVER_VERSION="$2" ;;
          --rdmacore-version) PIN_RDMACORE_VERSION="$2" ;;
        esac
        shift 2
        ;;
      --distro=*|--arch=*|--os-release=*|--components=*|--version=*|--driver-version=*|--rdmacore-version=*)
        local opt="${arg%%=*}"
        local val="${arg#*=}"
        if [[ -z "${val}" ]]; then
          log_error "Missing value for ${opt}"
          exit 1
        fi
        case "${opt}" in
          --distro) DISTRO_OVERRIDE="${val}" ;;
          --arch) ARCH_OVERRIDE="${val}" ;;
          --os-release) OS_RELEASE_PATH="${val}" ;;
          --components) COMPONENTS_CSV="${val}" ;;
          --version) PIN_VERSION="${val}" ;;
          --driver-version) PIN_DRIVER_VERSION="${val}" ;;
          --rdmacore-version) PIN_RDMACORE_VERSION="${val}" ;;
        esac
        shift
        ;;
      --install) DO_INSTALL="true"; shift ;;
      --no-install|--repo-only) DO_INSTALL="false"; shift ;;
      --skip-idpf) SKIP_IDPF="true"; shift ;;
      --no-skip-idpf) SKIP_IDPF="false"; shift ;;
      --doca-compat) DOCA_COMPAT="true"; shift ;;
      --no-doca-compat) DOCA_COMPAT="false"; shift ;;
      --dry-run) DRY_RUN="true"; shift ;;
      -h|--help) usage; exit 0 ;;
      *) log_error "Unknown option: ${arg}"; usage >&2; exit 1 ;;
    esac
  done
}

normalize_component() {
  local norm
  norm=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  if [[ "${norm}" == "rdma-core" || "${norm}" == "rdma_core" ]]; then
    norm="rdmacore"
  fi
  printf '%s' "${norm}"
}

has_component() {
  local wanted="$1"
  local item=""
  local raw_items=()
  IFS=',' read -r -a raw_items <<< "${COMPONENTS_CSV}"
  for item in "${raw_items[@]}"; do
    if [[ "$(normalize_component "${item}")" == "${wanted}" ]]; then
      return 0
    fi
  done
  return 1
}

validate_components() {
  local item=""
  local raw_items=()
  IFS=',' read -r -a raw_items <<< "${COMPONENTS_CSV}"
  if [[ ${#raw_items[@]} -eq 0 || -z "${COMPONENTS_CSV//,/}" ]]; then
    log_error "At least one component must be specified in --components."
    exit 1
  fi
  for item in "${raw_items[@]}"; do
    case "$(normalize_component "${item}")" in
      idpf|irdma|rdmacore) ;;
      *)
        log_error "Unsupported component '${item}'. Valid components: idpf, irdma, rdmacore."
        exit 1
        ;;
    esac
  done
}

detect_arch() {
  local raw_arch="${ARCH_OVERRIDE}"
  if [[ -z "${raw_arch}" ]]; then
    raw_arch=$(uname -m)
  fi
  case "${raw_arch}" in
    x86_64|amd64) CPU_ARCH="x86_64" ;;
    aarch64|arm64) CPU_ARCH="aarch64" ;;
    *)
      log_error "Unsupported CPU architecture '${raw_arch}'. Supported: x86_64, aarch64."
      exit 1
      ;;
  esac
}

lookup_distro_table() {
  local target_suffix="$1"
  local row=""
  for row in "${DISTRO_TABLE[@]}"; do
    local s_suf="" _s_fam="" s_maj="" s_pkg="" s_arch="" s_crb="" s_irdma="" s_eol=""
    IFS='|' read -r s_suf _s_fam s_maj s_pkg s_arch s_crb s_irdma s_eol <<< "${row}"
    if [[ "${s_suf}" == "${target_suffix}" ]]; then
      OS_SUFFIX="${s_suf}"
      OS_MAJOR="${s_maj}"
      PKG_MANAGER="${s_pkg}"
      SUPPORTED_ARCHES="${s_arch}"
      CRB_REPO="${s_crb}"
      IRDMA_PKG="${s_irdma}"
      EOL_SPEC="${s_eol}"
      AR_REPO="${s_suf}"
      return 0
    fi
  done
  return 1
}

parse_os_release() {
  local file_path="$1"
  OS_REL_ID=""
  OS_REL_VERSION_ID=""
  local line=""
  local dq_re='^"([^"]*)"[[:space:]]*(#.*)?$'
  local sq_re="^'([^']*)'[[:space:]]*(#.*)?$"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then
      continue
    fi
    [[ "${line}" == *=* ]] || continue
    local key="${line%%=*}"
    local val="${line#*=}"
    key="${key#"${key%%[![:space:]]*}"}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "${val}" =~ ${dq_re} ]]; then
      val="${BASH_REMATCH[1]}"
    elif [[ "${val}" =~ ${sq_re} ]]; then
      val="${BASH_REMATCH[1]}"
    else
      val="${val%%#*}"
      val="${val%"${val##*[![:space:]]}"}"
    fi
    case "${key}" in
      ID) OS_REL_ID="${val}" ;;
      VERSION_ID) OS_REL_VERSION_ID="${val}" ;;
    esac
  done < "${file_path}"
}

detect_distro() {
  local candidate="${DISTRO_OVERRIDE}"
  if [[ -z "${candidate}" ]]; then
    if [[ ! -f "${OS_RELEASE_PATH}" || ! -r "${OS_RELEASE_PATH}" ]]; then
      log_error "OS release file not found or unreadable at ${OS_RELEASE_PATH}. Use --distro to specify manually."
      exit 1
    fi
    parse_os_release "${OS_RELEASE_PATH}"
    case "${OS_REL_ID}" in
      rocky|rhel|almalinux|centos) candidate="rocky-linux-${OS_REL_VERSION_ID%%.*}" ;;
      ubuntu) candidate="ubuntu-${OS_REL_VERSION_ID//./}" ;;
      debian) candidate="debian-${OS_REL_VERSION_ID%%.*}" ;;
      *)
        log_error "Unsupported distribution ID='${OS_REL_ID}' (VERSION_ID='${OS_REL_VERSION_ID}')."
        exit 1
        ;;
    esac
  fi

  if ! lookup_distro_table "${candidate}"; then
    local supported=""
    local row=""
    for row in "${DISTRO_TABLE[@]}"; do
      supported+="${supported:+, }${row%%|*}"
    done
    log_error "Unsupported distribution '${candidate}'. Supported: ${supported}."
    exit 1
  fi

  if [[ " ${SUPPORTED_ARCHES} " != *" ${CPU_ARCH} "* ]]; then
    log_error "${OS_SUFFIX} on ${CPU_ARCH} is not supported (supported architectures: ${SUPPORTED_ARCHES})."
    exit 1
  fi
}

is_kernel_at_least_6_18() {
  local kver="$1"
  local major=""
  local minor=""
  major=$(printf '%s' "${kver}" | awk -F'[.-]' '{print $1}')
  minor=$(printf '%s' "${kver}" | awk -F'[.-]' '{print $2}')
  [[ "${major}" =~ ^[0-9]+$ && "${minor}" =~ ^[0-9]+$ ]] && \
    (( major > 6 || (major == 6 && minor >= 18) ))
}

is_idpf_builtin() {
  local kver="$1"
  [[ -f "/boot/config-${kver}" ]] && grep -q "^CONFIG_IDPF=y" "/boot/config-${kver}" 2>/dev/null && return 0
  [[ -f "/lib/modules/${kver}/modules.builtin" ]] && grep -q "/idpf\.ko" "/lib/modules/${kver}/modules.builtin" 2>/dev/null && return 0
  return 1
}

query_installed_libibverbs_version() {
  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    dpkg-query -W -f='${Status} ${Version}\n' libibverbs1 2>/dev/null | \
      awk '$1 == "install" && $3 == "installed" {print $4}' | head -n 1 || true
  else
    local ver=""
    if ver=$(rpm -q --queryformat '%{VERSION}-%{RELEASE}\n' libibverbs 2>/dev/null); then
      printf '%s' "${ver%%$'\n'*}"
    fi
  fi
}

is_doca_libibverbs_version() {
  local ver="$1"
  [[ -n "${ver}" ]] || return 1
  local clean_ver="${ver#*:}"
  printf '%s' "${clean_ver}" | grep -qiE 'doca|mlnx|ofed' && return 0
  local major=""
  major=$(printf '%s' "${clean_ver}" | awk -F'[.-]' '{print $1}')
  [[ "${major}" =~ ^[0-9]+$ ]] && (( major >= 1000 ))
}

has_installed_doca_packages() {
  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    dpkg-query -W -f='${Status} ${Package}\n' 2>/dev/null | \
      awk '$1 == "install" && $3 == "installed" && tolower($4) ~ /(doca|mlnx-ofed)/ {found=1} END {exit !found}'
  else
    rpm -qa 2>/dev/null | \
      awk 'tolower($0) ~ /(doca|mlnx-ofa)/ {found=1} END {exit !found}'
  fi
}

detect_doca_environment() {
  local ibv_ver=""
  ibv_ver=$(query_installed_libibverbs_version)
  if is_doca_libibverbs_version "${ibv_ver}"; then
    log_info "Detected DOCA libibverbs version (${ibv_ver}); enabling --doca-compat coexistence mode."
    return 0
  fi
  # Kernel-only DOCA packages (for example, Canonical doca-ofed-*-dkms) pair
  # with upstream-versioned distro libibverbs (such as 64.0-*) rather than
  # NVIDIA DOCA userspace (2601+). Only enable --doca-compat automatically when
  # DOCA userspace libibverbs is actually installed.
  if has_installed_doca_packages; then
    if [[ -n "${ibv_ver}" ]]; then
      log_info "Detected DOCA/MLNX-OFED packages with non-DOCA libibverbs (${ibv_ver}); using standard rdma-core userspace mode (pass --doca-compat to override)."
    else
      log_info "Detected DOCA/MLNX-OFED packages without DOCA libibverbs installed; using standard rdma-core userspace mode (pass --doca-compat to override)."
    fi
  fi
  return 1
}

resolve_doca_provider_version() {
  local explicit_pin="${PIN_RDMACORE_VERSION:-${PIN_VERSION}}"
  if [[ -n "${explicit_pin}" ]]; then
    printf '%s' "${explicit_pin}"
    return 0
  fi
  if [[ "${DRY_RUN}" == "true" ]]; then
    return 0
  fi
  local ibv_ver=""
  ibv_ver=$(query_installed_libibverbs_version)
  local clean_ver="${ibv_ver#*:}"
  case "${clean_ver}" in
    2601*|26.01*) printf '61.1-1' ;;
    2604*|26.04*) printf '63.1-1' ;;
    2607*|26.07*) printf '64.0' ;;
    2610*|26.10*) printf '64.0' ;;
    "") ;;
    *)
      log_warn "Unrecognized DOCA libibverbs version '${ibv_ver}'; falling back to latest ibverbs-providers-irdma-doca (use --rdmacore-version to pin explicitly)."
      ;;
  esac
}

validate_version_pins() {
  if [[ -n "${PIN_VERSION}" && ( -n "${PIN_DRIVER_VERSION}" || -n "${PIN_RDMACORE_VERSION}" ) ]]; then
    log_error "--version cannot be combined with --driver-version or --rdmacore-version."
    exit 1
  fi
  if [[ -z "${PIN_VERSION}" ]]; then
    return 0
  fi

  local has_drv="false"
  local has_rdma="false"
  if (has_component "idpf" && [[ "${SKIP_IDPF}" != "true" ]]) || has_component "irdma"; then
    has_drv="true"
  fi
  if has_component "rdmacore"; then
    has_rdma="true"
  fi

  if [[ "${has_drv}" == "true" && "${has_rdma}" == "true" ]]; then
    log_error "--version cannot be used when installing both kernel drivers (idpf/irdma) and rdmacore because they use different version schemes. Use --driver-version and/or --rdmacore-version, or restrict --components."
    exit 1
  elif [[ "${has_drv}" == "true" ]]; then
    PIN_DRIVER_VERSION="${PIN_VERSION}"
  elif [[ "${has_rdma}" == "true" ]]; then
    PIN_RDMACORE_VERSION="${PIN_VERSION}"
  fi
}

resolve_crb_repo() {
  if [[ "${PKG_MANAGER}" != "yum" || "${DO_INSTALL}" != "true" ]]; then
    return 0
  fi
  if [[ "${DRY_RUN}" == "true" && -n "${DISTRO_OVERRIDE}" ]]; then
    return 0
  fi
  if [[ -z "${CRB_REPO}" || "${CRB_REPO}" == "-" ]]; then
    return 0
  fi
  if ! command -v dnf >/dev/null 2>&1; then
    return 0
  fi

  local repo_ids=""
  repo_ids=$(dnf repolist --all -q 2>/dev/null | \
    awk 'NR == 1 && $1 == "repo" && $2 == "id" { next } NF > 0 { print $1 }' || true)
  if [[ -z "${repo_ids}" ]]; then
    return 0
  fi

  if grep -qxF -- "${CRB_REPO}" <<< "${repo_ids}"; then
    return 0
  fi

  local cand=""
  local exact_candidates=(
    "rhel-${OS_MAJOR}-for-${CPU_ARCH}-codeready-builder-rhui-rpms"
    "rhel-${OS_MAJOR}-for-${CPU_ARCH}-codeready-builder-rpms"
    "codeready-builder-for-rhel-${OS_MAJOR}-${CPU_ARCH}-rpms"
    "codeready-builder-for-rhel-${OS_MAJOR}-${CPU_ARCH}-rhui-rpms"
    "crb"
    "CRB"
    "powertools"
    "PowerTools"
  )
  for cand in "${exact_candidates[@]}"; do
    if grep -qxF -- "${cand}" <<< "${repo_ids}"; then
      log_info "Using CRB/CodeReady repository '${cand}' (default '${CRB_REPO}' not present)."
      CRB_REPO="${cand}"
      return 0
    fi
  done

  local fallback_pool=""
  fallback_pool=$(grep -iE 'codeready-builder' <<< "${repo_ids}" | \
    grep -iE "(^|[-_])rhel-${OS_MAJOR}([-_]|$)" | \
    grep -ivE '(debug|source)' || true)
  local preferred_pool=""
  preferred_pool=$(grep -ivE '(^|[-_])(eus|e4s|aus|beta)([-_]|$)' <<< "${fallback_pool}" || true)

  local matched=""
  local pool=""
  for pool in "${preferred_pool}" "${fallback_pool}"; do
    [[ -n "${pool}" ]] || continue
    matched=$(grep -F -- "${CPU_ARCH}" <<< "${pool}" | head -n 1 || true)
    if [[ -z "${matched}" ]]; then
      matched=$(head -n 1 <<< "${pool}" || true)
    fi
    if [[ -n "${matched}" ]]; then
      break
    fi
  done
  if [[ -n "${matched}" ]]; then
    log_info "Using CRB/CodeReady repository '${matched}' (default '${CRB_REPO}' not present)."
    CRB_REPO="${matched}"
    return 0
  fi

  log_warn "Could not find CRB/PowerTools/CodeReady Builder repository (expected '${CRB_REPO}'); continuing without --enablerepo for CRB."
  CRB_REPO=""
}

resolve_environment() {
  if [[ "${SKIP_IDPF}" == "auto" ]]; then
    local kver
    kver=$(uname -r)
    if [[ "${DRY_RUN}" == "false" || -z "${DISTRO_OVERRIDE}" ]] && is_idpf_builtin "${kver}"; then
      log_info "Detected CONFIG_IDPF=y built into kernel ${kver}; skipping idpf-dkms."
      SKIP_IDPF="true"
      USE_INTREE_IDPF="true"
    elif [[ "${DRY_RUN}" == "false" || -z "${DISTRO_OVERRIDE}" ]] && is_kernel_at_least_6_18 "${kver}"; then
      log_info "Detected kernel ${kver} (>= 6.18); skipping out-of-tree idpf-dkms and using in-tree idpf."
      SKIP_IDPF="true"
      USE_INTREE_IDPF="true"
    else
      SKIP_IDPF="false"
    fi
  fi

  if [[ "${DOCA_COMPAT}" == "auto" ]]; then
    if [[ "${DO_INSTALL}" == "true" && ( "${DRY_RUN}" == "false" || -z "${DISTRO_OVERRIDE}" ) ]] && detect_doca_environment; then
      DOCA_COMPAT="true"
    else
      DOCA_COMPAT="false"
    fi
  fi

  validate_version_pins
  resolve_crb_repo

  log_info "Detected environment: distro=${OS_SUFFIX}, arch=${CPU_ARCH}, pkg_manager=${PKG_MANAGER}"
  log_info "Artifact Registry target: project=${AR_PROJECT}, location=${AR_LOCATION}, repo=${AR_REPO}"
}

preflight_checks() {
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "Dry-run mode enabled; skipping root check."
    return 0
  fi
  if [[ "${EUID}" -ne 0 ]]; then
    log_error "This script must be run as root (e.g., via sudo)."
    exit 1
  fi
}

# ==============================================================================
# 4. Artifact Registry Repository Configuration
# ==============================================================================

wait_for_apt_lock() {
  if [[ "${DRY_RUN}" == "true" ]] || ! command -v fuser >/dev/null 2>&1; then
    return 0
  fi
  local attempt=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if (( attempt > 30 )); then
      log_warn "Timed out waiting for apt/dpkg lock; proceeding anyway."
      break
    fi
    log_info "Waiting for existing apt/dpkg process to release lock (attempt ${attempt}/30)..."
    sleep 5
  done
}

configure_eol_debian_repos() {
  if [[ "${EOL_SPEC}" == "-" ]]; then
    return 0
  fi
  local eol_mode="" eol_suite="" eol_policy=""
  IFS=':' read -r eol_mode eol_suite eol_policy <<< "${EOL_SPEC}"
  if [[ "${eol_mode}" != "archive" ]]; then
    return 0
  fi

  local sec_suite="${eol_suite}-security"
  local backports_comps="main contrib non-free"
  if [[ "${eol_suite}" == "buster" ]]; then
    sec_suite="buster/updates"
    backports_comps="main"
  fi
  local archive_sources
  archive_sources=$(cat <<EOF
deb https://archive.debian.org/debian ${eol_suite} main contrib non-free
deb https://archive.debian.org/debian-security ${sec_suite} main contrib non-free
deb https://archive.debian.org/debian ${eol_suite}-backports ${backports_comps}
EOF
)

  if [[ "${eol_policy}" == "on-fail" ]]; then
    if [[ "${DRY_RUN}" == "true" ]]; then
      printf '[DRY-RUN] If default APT mirrors fail, configure https://archive.debian.org for %s (%s)\n' "${OS_SUFFIX}" "${eol_suite}"
      return 0
    fi
    if grep -q "https://archive.debian.org" /etc/apt/sources.list 2>/dev/null; then
      return 0
    fi
    if env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get update >/dev/null 2>&1; then
      return 0
    fi
  elif [[ "${DRY_RUN}" == "false" ]] && grep -q "https://archive.debian.org" /etc/apt/sources.list 2>/dev/null; then
    return 0
  fi

  log_info "Configuring https://archive.debian.org repositories for EOL ${OS_SUFFIX} (${eol_suite})..."
  backup_file_once "/etc/apt/sources.list" "/etc/apt/sources.list.hpn-toolkit.bak"
  write_file "/etc/apt/sources.list" "${archive_sources}"
}

dearmor_pgp_key() {
  local armored_file="$1"
  local output_file="$2"
  if command -v gpg >/dev/null 2>&1; then
    gpg --batch --yes --dearmor -o "${output_file}" "${armored_file}"
    return $?
  fi
  # Fallback when gnupg is absent (e.g. minimal Debian images): decode each
  # RFC 4880 ASCII-armored block separately so multi-key bundles work too.
  : > "${output_file}"
  local in_block="false"
  local in_body="false"
  local b64_buf=""
  local decoded_blocks=0
  local line=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    case "${line}" in
      "-----BEGIN PGP PUBLIC KEY BLOCK-----"*)
        in_block="true"
        in_body="false"
        b64_buf=""
        ;;
      "-----END PGP PUBLIC KEY BLOCK-----"*)
        if [[ "${in_block}" == "true" && -n "${b64_buf}" ]]; then
          printf '%s\n' "${b64_buf}" | base64 -d >> "${output_file}"
          decoded_blocks=$((decoded_blocks + 1))
        fi
        in_block="false"
        in_body="false"
        b64_buf=""
        ;;
      *)
        if [[ "${in_block}" == "true" ]]; then
          if [[ "${in_body}" == "false" ]]; then
            if [[ -z "${line//[[:space:]]/}" ]]; then
              in_body="true"
            fi
          elif [[ "${line}" == =* ]]; then
            in_body="false"
          else
            b64_buf+="${line//[[:space:]]/}"
          fi
        fi
        ;;
    esac
  done < "${armored_file}"
  if (( decoded_blocks == 0 )); then
    log_error "Failed to extract PGP public key payload from ${armored_file}."
    return 1
  fi
}

install_apt_ar_keyring() {
  local key_url="https://${AR_LOCATION}-apt.pkg.dev/doc/repo-signing-key.gpg"
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] Fetch Artifact Registry GPG key from %s and install to %s\n' \
      "${key_url}" "${APT_AR_KEYRING}"
    return 0
  fi

  local tmp_dir=""
  tmp_dir=$(mktemp -d /tmp/hpn_toolkit_ar_key.XXXXXX)
  register_cleanup_path "${tmp_dir}"

  local armored_key="${tmp_dir}/repo-signing-key.asc"
  local dearmored_key="${tmp_dir}/repo-signing-key.gpg"

  # Fetch the signing key live over HTTPS rather than embedding key bytes so
  # Artifact Registry key rotations do not break the script (requires curl/wget).
  if command -v curl >/dev/null 2>&1; then
    run_cmd curl -fsSL "${key_url}" -o "${armored_key}"
  elif command -v wget >/dev/null 2>&1; then
    run_cmd wget -qO "${armored_key}" "${key_url}"
  else
    log_error "Neither curl nor wget is installed; cannot download Artifact Registry GPG key from ${key_url}."
    return 1
  fi

  if ! grep -q "^-----BEGIN PGP PUBLIC KEY BLOCK-----" "${armored_key}"; then
    log_error "Downloaded key from ${key_url} is not a valid ASCII-armored PGP public key."
    return 1
  fi

  dearmor_pgp_key "${armored_key}" "${dearmored_key}"
  if [[ ! -s "${dearmored_key}" ]]; then
    log_error "Dearmored Artifact Registry GPG keyring is empty."
    return 1
  fi

  local keyring_dir=""
  keyring_dir=$(dirname "${APT_AR_KEYRING}")
  mkdir -p "${keyring_dir}"
  install -m 0644 "${dearmored_key}" "${APT_AR_KEYRING}"
  rm -rf -- "${tmp_dir}"
  log_info "Installed Artifact Registry GPG keyring to ${APT_AR_KEYRING}"
}

# Remove superseded single-entry APT .list files targeting the same Artifact
# Registry project and repository so re-running after a filename change does not
# leave duplicate or conflicting Trusted/Signed-By definitions.
remove_superseded_apt_repo_files() {
  local sources_dir="${APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
  local target_file="${sources_dir}/hpn-toolkit-${AR_REPO}.list"
  if [[ ! -d "${sources_dir}" ]]; then
    return 0
  fi

  local loc_re=""
  local proj_re=""
  local repo_re=""
  loc_re=$(escape_ere "${AR_LOCATION}")
  proj_re=$(escape_ere "${AR_PROJECT}")
  repo_re=$(escape_ere "${AR_REPO}")
  local url_re="^[[:space:]]*deb[[:space:]]+(\\[[^]]+\\][[:space:]]+)?(ar\\+)?https://${loc_re}-apt\\.pkg\\.dev/projects/${proj_re}/?[[:space:]]+${repo_re}([[:space:]]|$)"

  local candidate=""
  for candidate in "${sources_dir}"/*.list; do
    [[ -f "${candidate}" && ! -L "${candidate}" ]] || continue
    [[ "${candidate}" != "${target_file}" ]] || continue
    local active_line=""
    local line_count=0
    local line=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
      line="${line%$'\r'}"
      if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then
        continue
      fi
      line_count=$((line_count + 1))
      active_line="${line}"
    done < "${candidate}"
    if (( line_count == 1 )) && [[ "${active_line}" =~ ${url_re} ]]; then
      log_info "Removing superseded APT repository file: ${candidate}"
      run_cmd rm -f -- "${candidate}"
    fi
  done
}

# Remove superseded single-section YUM .repo files targeting the same Artifact
# Registry project and repository so an older filename cannot shadow
# hpn-toolkit-${AR_REPO}.repo or trigger duplicate repo warnings.
remove_superseded_yum_repo_files() {
  local repos_dir="${YUM_REPOS_DIR:-/etc/yum.repos.d}"
  local target_file="${repos_dir}/hpn-toolkit-${AR_REPO}.repo"
  if [[ ! -d "${repos_dir}" ]]; then
    return 0
  fi

  local loc_re=""
  local proj_re=""
  local repo_re=""
  loc_re=$(escape_ere "${AR_LOCATION}")
  proj_re=$(escape_ere "${AR_PROJECT}")
  repo_re=$(escape_ere "${AR_REPO}")
  local url_re="^[[:space:]]*baseurl[[:space:]]*=[[:space:]]*(ar\\+)?https://${loc_re}-yum\\.pkg\\.dev/projects/${proj_re}/${repo_re}/?[[:space:]]*$"

  local candidate=""
  for candidate in "${repos_dir}"/*.repo; do
    [[ -f "${candidate}" && ! -L "${candidate}" ]] || continue
    [[ "${candidate}" != "${target_file}" ]] || continue
    local section_count=0
    local baseurl_count=0
    local matched_url="false"
    local line=""
    while IFS= read -r line || [[ -n "${line}" ]]; do
      line="${line%$'\r'}"
      if [[ "${line}" =~ ^[[:space:]]*(#|;|$) ]]; then
        continue
      fi
      if [[ "${line}" =~ ^[[:space:]]*\[[^]]+\][[:space:]]*$ ]]; then
        section_count=$((section_count + 1))
      elif [[ "${line}" =~ ^[[:space:]]*baseurl[[:space:]]*= ]]; then
        baseurl_count=$((baseurl_count + 1))
        if [[ "${line}" =~ ${url_re} ]]; then
          matched_url="true"
        fi
      fi
    done < "${candidate}"
    if (( section_count == 1 && baseurl_count == 1 )) && [[ "${matched_url}" == "true" ]]; then
      log_info "Removing superseded YUM repository file: ${candidate}"
      run_cmd rm -f -- "${candidate}"
    fi
  done
}

configure_repositories() {
  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    wait_for_apt_lock
    install_apt_ar_keyring
    write_file "/etc/apt/apt.conf.d/99hpn-toolkit-retries" "$(cat <<'EOF'
Acquire::Retries "3";
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
EOF
)"
    write_file "/etc/apt/sources.list.d/hpn-toolkit-${AR_REPO}.list" \
      "deb [signed-by=${APT_AR_KEYRING}] https://${AR_LOCATION}-apt.pkg.dev/projects/${AR_PROJECT} ${AR_REPO} main"
    remove_superseded_apt_repo_files
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get update \
      -o "Dir::Etc::sourcelist=sources.list.d/hpn-toolkit-${AR_REPO}.list" \
      -o "Dir::Etc::sourceparts=-" \
      -o "APT::Get::List-Cleanup=0" || return $?
    if [[ "${DO_INSTALL}" == "true" ]]; then
      configure_eol_debian_repos
      run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get update || true
    fi
  else
    # Artifact Registry does not support YUM repo_gpgcheck=1 (fails on Rocky
    # Linux 10 with 'repomd.xml GPG signature verification error: Bad PGP
    # signature'); transport integrity is enforced over HTTPS.
    write_file "/etc/yum.repos.d/hpn-toolkit-${AR_REPO}.repo" "$(cat <<EOF
[${AR_REPO}]
name=HPN Toolkit Artifact Registry (${AR_REPO})
baseurl=https://${AR_LOCATION}-yum.pkg.dev/projects/${AR_PROJECT}/${AR_REPO}
enabled=1
repo_gpgcheck=0
gpgcheck=0
priority=1
metadata_expire=0
EOF
)"
    remove_superseded_yum_repo_files
    run_cmd dnf makecache -y --disablerepo="*" --enablerepo="${AR_REPO}" --refresh || return $?
  fi
}

# ==============================================================================
# 5. Package Resolution & Installation from Artifact Registry
# ==============================================================================

select_newest_deb_version() {
  local best=""
  local cand=""
  while IFS= read -r cand; do
    [[ -n "${cand}" ]] || continue
    if [[ -z "${best}" ]] || dpkg --compare-versions "${cand}" gt "${best}"; then
      best="${cand}"
    fi
  done
  printf '%s' "${best}"
}

resolve_apt_package_target() {
  local pkg="$1"
  local ver_prefix="${2-${PIN_VERSION}}"
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '%s' "${pkg}${ver_prefix:+=${ver_prefix}}"
    return 0
  fi

  local ar_origin="${AR_LOCATION}-apt.pkg.dev/projects/${AR_PROJECT} ${AR_REPO}/"
  local candidates=""
  candidates=$(apt-cache madison "${pkg}" | grep -F -- "${ar_origin}" | awk -F'|' '{gsub(/[ \t\r\n]+/, "", $2); print $2}' || true)
  local ver=""
  if [[ -n "${candidates}" ]]; then
    if [[ -n "${ver_prefix}" ]]; then
      local ver_re
      ver_re=$(escape_ere "${ver_prefix}")
      if [[ "${ver_prefix}" == *:* ]]; then
        candidates=$(printf '%s\n' "${candidates}" | grep -E -- "^${ver_re}([.-]|$)" || true)
      else
        candidates=$(printf '%s\n' "${candidates}" | grep -E -- "^([0-9]+:)?${ver_re}([.-]|$)" || true)
      fi
    fi
    if [[ -n "${candidates}" ]]; then
      ver=$(printf '%s\n' "${candidates}" | select_newest_deb_version)
    fi
  fi
  if [[ -z "${ver}" ]]; then
    log_error "Package '${pkg}' ${ver_prefix:+(version ${ver_prefix}) }not found in APT repo '${AR_REPO}'."
    exit 1
  fi
  printf '%s=%s' "${pkg}" "${ver}"
}

resolve_yum_package_target() {
  local pkg="$1"
  local arches="${2:-${CPU_ARCH},noarch}"
  local ver_prefix="${3-${PIN_VERSION}}"
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '%s' "${pkg}${ver_prefix:+-${ver_prefix}}"
    return 0
  fi

  local arch_list=()
  IFS=',' read -r -a arch_list <<< "${arches}"
  local query_specs=("${pkg}")
  if [[ -n "${ver_prefix}" ]]; then
    query_specs=()
    local a=""
    for a in "${arch_list[@]}"; do
      if [[ "${ver_prefix}" == *-* ]]; then
        query_specs+=("${pkg}-${ver_prefix}.${a}" "${pkg}-${ver_prefix}.*.${a}")
      else
        query_specs+=("${pkg}-${ver_prefix}-*.${a}" "${pkg}-${ver_prefix}.*-*.${a}")
      fi
    done
  fi

  local rows=""
  rows=$(dnf repoquery -q --disablerepo="*" --enablerepo="${AR_REPO}" \
    --arch="${arches}" --latest-limit=1 \
    --queryformat '%{name}|%{epoch}|%{version}-%{release}|%{arch}\n' \
    "${query_specs[@]}" 2>/dev/null || true)

  local nevra=""
  if [[ -n "${rows}" ]]; then
    local pat=""
    if [[ -n "${ver_prefix}" ]]; then
      pat="^$(escape_ere "${ver_prefix}")([.-]|$)"
    fi
    local a="" name="" ep="" vr="" arch="" evr=""
    for a in "${arch_list[@]}"; do
      while IFS='|' read -r name ep vr arch; do
        [[ "${name}" == "${pkg}" && "${arch}" == "${a}" ]] || continue
        if [[ -z "${ep}" || "${ep}" == "(none)" ]]; then
          ep="0"
        fi
        evr="${ep}:${vr}"
        if [[ -n "${pat}" ]]; then
          local target="${vr}"
          if [[ "${ver_prefix}" == *:* ]]; then
            target="${evr}"
          fi
          [[ "${target}" =~ ${pat} ]] || continue
        fi
        nevra="${name}-${evr}.${arch}"
        break 2
      done <<< "${rows}"
    done
  fi

  if [[ -z "${nevra}" ]]; then
    log_error "Package '${pkg}' ${ver_prefix:+(version ${ver_prefix}) }not found in YUM repo '${AR_REPO}' (arch: ${arches})."
    exit 1
  fi
  printf '%s' "${nevra}"
}

rpm_query_installed_evr() {
  local pkg_name="$1"
  local pkg_arch="${2:-}"
  local query_target="${pkg_name}"
  if [[ -n "${pkg_arch}" ]]; then
    query_target="${pkg_name}.${pkg_arch}"
  fi
  local raw=""
  if ! raw=$(rpm -q --queryformat '%{EPOCH}|%{VERSION}-%{RELEASE}\n' "${query_target}" 2>/dev/null); then
    return 1
  fi
  if [[ "${raw}" == *$'\n'* ]]; then
    local dup_summary=""
    dup_summary=$(printf '%s\n' "${raw}" | tr '\n' ',' | sed 's/,$//')
    log_error "Multiple installed RPM instances found for '${query_target}' (${dup_summary}); resolve duplicate RPMs before continuing."
    return 2
  fi
  local ep="${raw%%|*}"
  local vr="${raw#*|}"
  if [[ -z "${ep}" || "${ep}" == "(none)" ]]; then
    ep="0"
  fi
  printf '%s:%s' "${ep}" "${vr}"
}

# Pure-Bash implementation of RPM's rpmvercmp() for version/release strings.
# Prints 1 if a > b, -1 if a < b, 0 if equal.
rpm_vercmp_str() {
  local a="$1"
  local b="$2"
  local LC_ALL=C
  if [[ "${a}" == "${b}" ]]; then
    printf '0'
    return 0
  fi

  local sep_re='^[^A-Za-z0-9~^]+'
  local num_re='^[0-9]+'
  local alpha_re='^[A-Za-z]+'
  while [[ -n "${a}" || -n "${b}" ]]; do
    if [[ "${a}" =~ ${sep_re} ]]; then
      a="${a:${#BASH_REMATCH[0]}}"
    fi
    if [[ "${b}" =~ ${sep_re} ]]; then
      b="${b:${#BASH_REMATCH[0]}}"
    fi

    if [[ "${a}" == ~* || "${b}" == ~* ]]; then
      if [[ "${a}" != ~* ]]; then
        printf '1'
        return 0
      fi
      if [[ "${b}" != ~* ]]; then
        printf '%s' '-1'
        return 0
      fi
      a="${a:1}"
      b="${b:1}"
      continue
    fi

    if [[ "${a}" == ^* || "${b}" == ^* ]]; then
      if [[ -z "${a}" ]]; then
        printf '%s' '-1'
        return 0
      fi
      if [[ -z "${b}" ]]; then
        printf '1'
        return 0
      fi
      if [[ "${a}" != ^* ]]; then
        printf '1'
        return 0
      fi
      if [[ "${b}" != ^* ]]; then
        printf '%s' '-1'
        return 0
      fi
      a="${a:1}"
      b="${b:1}"
      continue
    fi

    if [[ -z "${a}" || -z "${b}" ]]; then
      break
    fi

    local isnum="false"
    local seg_a=""
    local seg_b=""
    if [[ "${a}" =~ ${num_re} ]]; then
      isnum="true"
      seg_a="${BASH_REMATCH[0]}"
      a="${a:${#seg_a}}"
      if [[ "${b}" =~ ${num_re} ]]; then
        seg_b="${BASH_REMATCH[0]}"
        b="${b:${#seg_b}}"
      fi
    elif [[ "${a}" =~ ${alpha_re} ]]; then
      seg_a="${BASH_REMATCH[0]}"
      a="${a:${#seg_a}}"
      if [[ "${b}" =~ ${alpha_re} ]]; then
        seg_b="${BASH_REMATCH[0]}"
        b="${b:${#seg_b}}"
      fi
    fi

    if [[ -z "${seg_b}" ]]; then
      if [[ "${isnum}" == "true" ]]; then
        printf '1'
      else
        printf '%s' '-1'
      fi
      return 0
    fi

    if [[ "${isnum}" == "true" ]]; then
      seg_a="${seg_a#"${seg_a%%[!0]*}"}"
      seg_b="${seg_b#"${seg_b%%[!0]*}"}"
      if (( ${#seg_a} > ${#seg_b} )); then
        printf '1'
        return 0
      elif (( ${#seg_a} < ${#seg_b} )); then
        printf '%s' '-1'
        return 0
      fi
    fi

    if [[ "${seg_a}" > "${seg_b}" ]]; then
      printf '1'
      return 0
    elif [[ "${seg_a}" < "${seg_b}" ]]; then
      printf '%s' '-1'
      return 0
    fi
  done

  if [[ -z "${a}" && -z "${b}" ]]; then
    printf '0'
  elif [[ -z "${a}" ]]; then
    printf '%s' '-1'
  else
    printf '1'
  fi
}

# Returns 0 if evr1 > evr2 (RPM version ordering), 1 otherwise.
rpm_evr_gt() {
  local evr1="$1"
  local evr2="$2"
  [[ "${evr1}" != "${evr2}" ]] || return 1

  local ep1="${evr1%%:*}"
  local vr1="${evr1#*:}"
  local ep2="${evr2%%:*}"
  local vr2="${evr2#*:}"
  if [[ "${ep1}" =~ ^[0-9]+$ && "${ep2}" =~ ^[0-9]+$ ]]; then
    if (( ep1 > ep2 )); then
      return 0
    elif (( ep1 < ep2 )); then
      return 1
    fi
  fi

  if command -v rpmdev-vercmp >/dev/null 2>&1; then
    local rc=0
    rpmdev-vercmp "${evr1}" "${evr2}" >/dev/null 2>&1 || rc=$?
    [[ "${rc}" -eq 11 ]]
    return
  fi

  local py_bin=""
  for py_bin in python3 "${RPM_PLATFORM_PYTHON:-/usr/libexec/platform-python}"; do
    [[ -n "${py_bin}" ]] || continue
    if command -v "${py_bin}" >/dev/null 2>&1; then
      local py_cmp=""
      py_cmp=$(cd / && "${py_bin}" -I -c '
import sys
try:
  import rpm
except ImportError:
  sys.exit(2)
ep1, vr1, ep2, vr2 = sys.argv[1:5]
v1, _, r1 = vr1.partition("-")
v2, _, r2 = vr2.partition("-")
print(rpm.labelCompare((ep1, v1, r1), (ep2, v2, r2)))
' "${ep1}" "${vr1}" "${ep2}" "${vr2}" 2>/dev/null) || true
      if [[ "${py_cmp}" == "1" ]]; then
        return 0
      elif [[ "${py_cmp}" == "0" || "${py_cmp}" == "-1" ]]; then
        return 1
      fi
    fi
  done

  local v1="${vr1%%-*}"
  local r1=""
  if [[ "${vr1}" == *-* ]]; then
    r1="${vr1#*-}"
  fi
  local v2="${vr2%%-*}"
  local r2=""
  if [[ "${vr2}" == *-* ]]; then
    r2="${vr2#*-}"
  fi
  local cmp=""
  cmp=$(rpm_vercmp_str "${v1}" "${v2}")
  if [[ "${cmp}" != "0" ]]; then
    [[ "${cmp}" == "1" ]]
    return
  fi
  cmp=$(rpm_vercmp_str "${r1}" "${r2}")
  [[ "${cmp}" == "1" ]]
}

# Parses an epoch-qualified NEVRA (name-epoch:version-release.arch) into
# PARSED_RPM_NAME, PARSED_RPM_ARCH, and PARSED_RPM_EVR. Returns 1 if no epoch
# delimiter (':') is present.
parse_yum_nevra() {
  local nevra="$1"
  [[ "${nevra}" == *:* ]] || return 1
  local before_colon="${nevra%%:*}"
  local after_colon="${nevra#*:}"
  PARSED_RPM_NAME="${before_colon%-*}"
  local pkg_epoch="${before_colon##*-}"
  local pkg_vr="${after_colon%.*}"
  PARSED_RPM_ARCH="${after_colon##*.}"
  PARSED_RPM_EVR="${pkg_epoch}:${pkg_vr}"
}

# Usage: dnf_install_exact_targets <dnf_flags...> --targets <nevras...> [--extras <pkgs...>]
# Plain `dnf install <NEVRA>` is insufficient when replacing a higher-EVR
# installed package (e.g., Rocky Linux 10 BaseOS Epoch-1 rdma-core -> Artifact
# Registry Epoch-0, or pinned downgrades): DNF `install` refuses to downgrade
# (exiting 0 with "Nothing to do" or failing under best=True), whereas
# `dnf downgrade` skips packages not yet installed. We keep separate downgrade
# and install transactions because `dnf shell` was removed in DNF5 (Rocky 10)
# while `dnf do` does not exist in DNF4 (Rocky 8/9). `--allowerasing` is
# restricted to `dnf downgrade` (needed for cross-epoch dependency replacement)
# and omitted from `dnf install` so normal installs/upgrades never unexpectedly
# erase dependent packages.
dnf_install_exact_targets() {
  local dnf_flags=()
  local exact_targets=()
  local extra_pkgs=()
  local section="flags"
  local arg=""
  for arg in "$@"; do
    case "${arg}" in
      --targets) section="targets" ;;
      --extras) section="extras" ;;
      *)
        case "${section}" in
          flags) dnf_flags+=("${arg}") ;;
          targets) exact_targets+=("${arg}") ;;
          extras) extra_pkgs+=("${arg}") ;;
        esac
        ;;
    esac
  done

  if [[ ${#exact_targets[@]} -eq 0 && ${#extra_pkgs[@]} -eq 0 ]]; then
    return 0
  fi

  if [[ "${DRY_RUN}" == "true" ]]; then
    run_cmd dnf -y "${dnf_flags[@]+"${dnf_flags[@]}"}" install \
      "${exact_targets[@]+"${exact_targets[@]}"}" \
      "${extra_pkgs[@]+"${extra_pkgs[@]}"}"
    return 0
  fi

  local downgrade_targets=()
  local install_targets=()
  local nevra=""
  for nevra in "${exact_targets[@]+"${exact_targets[@]}"}"; do
    if ! parse_yum_nevra "${nevra}"; then
      install_targets+=("${nevra}")
      continue
    fi
    local pkg_name="${PARSED_RPM_NAME}"
    local pkg_arch="${PARSED_RPM_ARCH}"
    local target_evr="${PARSED_RPM_EVR}"

    local installed_evr=""
    local query_rc=0
    installed_evr=$(rpm_query_installed_evr "${pkg_name}" "${pkg_arch}") || query_rc=$?
    if [[ "${query_rc}" -eq 0 ]]; then
      if [[ "${installed_evr}" == "${target_evr}" ]]; then
        continue
      elif rpm_evr_gt "${installed_evr}" "${target_evr}"; then
        downgrade_targets+=("${nevra}")
      else
        install_targets+=("${nevra}")
      fi
    elif [[ "${query_rc}" -eq 2 ]]; then
      return 1
    else
      install_targets+=("${nevra}")
    fi
  done

  if [[ ${#downgrade_targets[@]} -eq 0 ]]; then
    if [[ ${#install_targets[@]} -gt 0 || ${#extra_pkgs[@]} -gt 0 ]]; then
      run_cmd dnf -y "${dnf_flags[@]+"${dnf_flags[@]}"}" install \
        "${install_targets[@]+"${install_targets[@]}"}" \
        "${extra_pkgs[@]+"${extra_pkgs[@]}"}"
    else
      log_info "All target RPM packages are already installed at the exact requested versions."
    fi
  else
    log_warn "Downgrading installed RPM package(s) with --allowerasing (review DNF transaction output for any removed dependent packages): ${downgrade_targets[*]}"
    run_cmd dnf -y "${dnf_flags[@]+"${dnf_flags[@]}"}" downgrade --allowerasing \
      "${downgrade_targets[@]}"
    if [[ ${#install_targets[@]} -gt 0 || ${#extra_pkgs[@]} -gt 0 ]]; then
      run_cmd dnf -y "${dnf_flags[@]+"${dnf_flags[@]}"}" install \
        "${install_targets[@]+"${install_targets[@]}"}" \
        "${extra_pkgs[@]+"${extra_pkgs[@]}"}"
    fi
  fi

  local verify_failed="false"
  for nevra in "${exact_targets[@]+"${exact_targets[@]}"}"; do
    parse_yum_nevra "${nevra}" || continue
    local pkg_name="${PARSED_RPM_NAME}"
    local pkg_arch="${PARSED_RPM_ARCH}"
    local target_evr="${PARSED_RPM_EVR}"

    local actual_evr=""
    actual_evr=$(rpm_query_installed_evr "${pkg_name}" "${pkg_arch}" || true)
    if [[ "${actual_evr}" != "${target_evr}" ]]; then
      log_error "Expected RPM '${pkg_name}' at version '${target_evr}', but found '${actual_evr:-not installed}'."
      verify_failed="true"
    fi
  done
  if [[ "${verify_failed}" == "true" ]]; then
    return 1
  fi
}

verify_dkms_modules() {
  if [[ $# -eq 0 ]]; then
    return 0
  fi
  local kver
  kver=$(uname -r)
  if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] Verify DKMS modules installed for kernel %s: %s\n' "${kver}" "$*"
    return 0
  fi

  local status_out=""
  status_out=$(dkms status -k "${kver}" 2>/dev/null || true)
  local kver_re=""
  kver_re=$(escape_ere "${kver}")

  local missing=()
  local mod=""
  for mod in "$@"; do
    if ! grep -qE "^${mod}(-dkms)?[,/].*,[[:space:]]*${kver_re}(,[^:]*)?:[[:space:]]*installed([[:space:]]|$)" <<< "${status_out}"; then
      missing+=("${mod}")
    fi
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "DKMS failed to build/install required module(s) for kernel ${kver}: ${missing[*]}"
    if [[ -n "${status_out}" ]]; then
      log_error "Current 'dkms status -k ${kver}' output:"
      printf '%s\n' "${status_out}" >&2
    fi
    for mod in "${missing[@]}"; do
      log_error "Check DKMS build logs under /var/lib/dkms/${mod}*/ (e.g., build/make.log)."
    done
    log_error "Fix the DKMS build issue (e.g., install matching kernel headers for ${kver}) and re-run this script to complete module configuration."
    return 1
  fi
  log_info "Verified DKMS modules installed for kernel ${kver}: $*"
}

install_driver_prereqs() {
  local kver
  kver=$(uname -r)
  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    wait_for_apt_lock
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
      --no-install-recommends dkms fakeroot patch gawk
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
      build-essential unifdef libelf-dev "linux-headers-${kver}"
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y dh-dkms || true
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
      "linux-modules-extra-${kver}" || true
  else
    run_cmd dnf install -y --disablerepo="ciq-sigcloud-next*" epel-release || true
    run_cmd dnf install -y --disableexcludes=all --disablerepo="ciq-sigcloud-next*" \
      dkms dnf-plugins-core gcc make
    run_cmd dnf install -y --disableexcludes=all \
      "kernel-devel-${kver}" "kernel-headers-${kver}" "kernel-modules-extra-${kver}" || \
      run_cmd dnf install -y --disableexcludes=all "kernel-devel-${kver}"
    run_cmd dnf install -y --disableexcludes=all "kernel-devel-matched-${kver}" || true
    local crb_args=()
    if [[ -n "${CRB_REPO}" && "${CRB_REPO}" != "-" ]]; then
      crb_args+=("--enablerepo=${CRB_REPO}")
    fi
    run_cmd dnf "${crb_args[@]+"${crb_args[@]}"}" install -y --disableexcludes=all \
      --disablerepo="ciq-sigcloud-next*" unifdef
  fi
}

install_kernel_drivers() {
  local install_idpf="false"
  local install_irdma="false"
  if has_component "idpf" && [[ "${SKIP_IDPF}" != "true" ]]; then
    install_idpf="true"
  fi
  if has_component "irdma"; then
    install_irdma="true"
  fi
  if [[ "${install_idpf}" == "false" && "${install_irdma}" == "false" ]]; then
    return 0
  fi

  install_driver_prereqs

  if [[ "${PKG_MANAGER}" == "apt" ]]; then
    local apt_targets=()
    if [[ "${install_idpf}" == "true" ]]; then
      local idpf_target
      idpf_target=$(resolve_apt_package_target "idpf-dkms" "${PIN_DRIVER_VERSION}")
      apt_targets+=("${idpf_target}")
    fi
    if [[ "${install_irdma}" == "true" ]]; then
      local irdma_target
      irdma_target=$(resolve_apt_package_target "${IRDMA_PKG}" "${PIN_DRIVER_VERSION}")
      apt_targets+=("${irdma_target}")
    fi
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
      --no-install-recommends --reinstall --allow-downgrades "${apt_targets[@]}"
  else
    local drv_arches="${CPU_ARCH},noarch"
    if [[ "${CPU_ARCH}" == "aarch64" ]]; then
      drv_arches="aarch64,noarch,x86_64"
    fi
    local yum_targets=()
    if [[ "${install_idpf}" == "true" ]]; then
      local idpf_target
      idpf_target=$(resolve_yum_package_target "idpf-dkms" "${drv_arches}" "${PIN_DRIVER_VERSION}")
      yum_targets+=("${idpf_target}")
    fi
    if [[ "${install_irdma}" == "true" ]]; then
      local irdma_target
      irdma_target=$(resolve_yum_package_target "${IRDMA_PKG}" "${drv_arches}" "${PIN_DRIVER_VERSION}")
      yum_targets+=("${irdma_target}")
    fi

    if [[ "${CPU_ARCH}" == "aarch64" ]]; then
      local rpm_tmp_dir="/tmp/hpn_toolkit_ar_rpms.XXXXXX"
      if [[ "${DRY_RUN}" == "true" ]]; then
        printf '[DRY-RUN] mktemp -d /tmp/hpn_toolkit_ar_rpms.XXXXXX\n'
      else
        rpm_tmp_dir=$(mktemp -d /tmp/hpn_toolkit_ar_rpms.XXXXXX)
        register_cleanup_path "${rpm_tmp_dir}"
      fi
      run_cmd dnf -y --disableexcludes=all --disablerepo="*" --enablerepo="${AR_REPO}" \
        download --arch="${drv_arches}" --destdir="${rpm_tmp_dir}" "${yum_targets[@]}"
      if [[ "${DRY_RUN}" == "true" ]]; then
        printf '[DRY-RUN] rpm -Uvh --oldpackage --replacepkgs --ignorearch %s/*.rpm\n' "${rpm_tmp_dir}"
      else
        rpm -Uvh --oldpackage --replacepkgs --ignorearch "${rpm_tmp_dir}"/*.rpm
      fi
      run_cmd rm -rf "${rpm_tmp_dir}"
    else
      dnf_install_exact_targets \
        --disableexcludes=all --disablerepo="ciq-sigcloud-next*" \
        --targets "${yum_targets[@]}"
    fi
  fi

  run_cmd dkms autoinstall || true

  local expected_dkms=()
  if [[ "${install_idpf}" == "true" ]]; then
    expected_dkms+=("idpf")
  fi
  if [[ "${install_irdma}" == "true" ]]; then
    expected_dkms+=("irdma")
  fi
  verify_dkms_modules "${expected_dkms[@]}"
}

install_rdmacore() {
  has_component "rdmacore" || return 0

  if [[ "${DOCA_COMPAT}" == "true" ]]; then
    log_info "Installing ibverbs-providers-irdma-doca (DOCA coexistence mode)..."
    local doca_ver=""
    doca_ver=$(resolve_doca_provider_version)
    if [[ "${PKG_MANAGER}" == "apt" ]]; then
      local doca_target
      doca_target=$(resolve_apt_package_target "ibverbs-providers-irdma-doca" "${doca_ver}")
      run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
        --allow-downgrades -t "${AR_REPO}" "${doca_target}"
    else
      local doca_target
      doca_target=$(resolve_yum_package_target "ibverbs-providers-irdma-doca" "${CPU_ARCH},noarch" "${doca_ver}")
      dnf_install_exact_targets \
        --disableexcludes=all --disablerepo="*" --enablerepo="${AR_REPO}" \
        --targets "${doca_target}"
    fi
  elif [[ "${PKG_MANAGER}" == "apt" ]]; then
    log_info "Installing rdma-core userspace stack from ${AR_REPO}..."
    local rdma_ver="${PIN_RDMACORE_VERSION}"
    if [[ "${DRY_RUN}" == "false" ]]; then
      local rdma_target
      rdma_target=$(resolve_apt_package_target "rdma-core" "${PIN_RDMACORE_VERSION}")
      rdma_ver="${rdma_target#*=}"
    fi
    local pinned_pkgs=()
    local p=""
    for p in "${APT_RDMA_PKGS[@]}"; do
      pinned_pkgs+=("${p}${rdma_ver:+=${rdma_ver}}")
    done
    run_cmd env NEEDRESTART_MODE=l DEBIAN_FRONTEND=noninteractive apt-get install -y \
      --allow-downgrades -t "${AR_REPO}" "${pinned_pkgs[@]}" numactl pciutils
    run_cmd systemctl disable --now ibacm.socket ibacm.service || true
    run_cmd systemctl mask ibacm.socket ibacm.service || true
  else
    log_info "Installing rdma-core userspace stack from ${AR_REPO}..."
    local versioned_pkgs=()
    local p=""
    if [[ "${DRY_RUN}" == "false" ]]; then
      for p in "${YUM_RDMA_PKGS[@]}"; do
        local pkg_nevra
        pkg_nevra=$(resolve_yum_package_target "${p}" "${CPU_ARCH},noarch" "${PIN_RDMACORE_VERSION}")
        versioned_pkgs+=("${pkg_nevra}")
      done
    else
      for p in "${YUM_RDMA_PKGS[@]}"; do
        versioned_pkgs+=("${p}${PIN_RDMACORE_VERSION:+-${PIN_RDMACORE_VERSION}}")
      done
    fi
    local rdma_enablerepo="${AR_REPO}"
    if [[ -n "${CRB_REPO}" && "${CRB_REPO}" != "-" ]]; then
      rdma_enablerepo="${CRB_REPO},${AR_REPO}"
    fi
    dnf_install_exact_targets \
      --disableexcludes=all --disablerepo="ciq-sigcloud-next*" \
      --enablerepo="${rdma_enablerepo}" \
      --targets "${versioned_pkgs[@]}" \
      --extras numactl pciutils
    run_cmd systemctl enable --now iwpmd || true
  fi

  write_file "/etc/libibverbs.d/irdma.driver" "driver irdma"
  run_cmd ldconfig
  run_cmd udevadm trigger || true
  run_cmd udevadm settle || true
}

# ==============================================================================
# 6. Kernel Module Configuration, Live irdma Reload & Summary
# ==============================================================================

has_idpf_pci_device() {
  local dev=""
  for dev in /sys/bus/pci/drivers/idpf/[0-9a-f]*; do
    if [[ -e "${dev}" ]]; then
      return 0
    fi
  done
  return 1
}

has_irdma_ib_device() {
  local ib_dev=""
  for ib_dev in /sys/class/infiniband/*; do
    [[ -e "${ib_dev}" ]] || continue
    local mod_link=""
    mod_link=$(readlink "${ib_dev}/device/driver/module" 2>/dev/null || true)
    if [[ "${mod_link}" == */irdma || "$(basename "${ib_dev}")" == *irdma* || "$(basename "${ib_dev}")" == roce* ]]; then
      return 0
    fi
  done
  return 1
}

# Trigger add uevents for Intel IDPF PFs (0x8086:0x1452) still at 0 VFs so
# 75-gce-network.rules or the backup 80-gce-sriov-backup.rules packaged in
# irdma-dkms/irdma enables VFs on BYOS images and CONFIG_IDPF=y kernels before
# modprobe irdma without re-triggering non-IDPF NICs (e.g., CX-9) or existing
# VFs.
enable_idpf_sriov_fallback() {
  local sys_net_dir="${SYSFS_NET_DIR:-/sys/class/net}"
  local net_dir=""
  local iface=""
  local triggered="false"
  local vendor=""
  local dev_id=""
  local numvfs=""
  local totalvfs=""

  run_cmd udevadm control --reload || true
  for net_dir in "${sys_net_dir}"/*; do
    [[ -e "${net_dir}/device/sriov_numvfs" ]] || continue
    read -r vendor 2>/dev/null < "${net_dir}/device/vendor" || continue
    read -r dev_id 2>/dev/null < "${net_dir}/device/device" || continue
    [[ "${vendor}" == "0x8086" && "${dev_id}" == "0x1452" ]] || continue
    read -r numvfs 2>/dev/null < "${net_dir}/device/sriov_numvfs" || continue
    read -r totalvfs 2>/dev/null < "${net_dir}/device/sriov_totalvfs" || continue
    if [[ "${numvfs}" == "0" && "${totalvfs}" =~ ^[0-9]+$ ]] && (( 10#${totalvfs} > 0 )); then
      iface="${net_dir##*/}"
      run_cmd udevadm trigger --action=add --subsystem-match=net --sysname-match="${iface}" || true
      triggered="true"
    fi
  done
  if [[ "${triggered}" == "true" ]]; then
    run_cmd udevadm settle --timeout=10 || true
  fi
}

reload_and_verify_modules() {
  local kver
  kver=$(uname -r)
  local idpf_installed="false"
  if has_component "idpf" && [[ "${SKIP_IDPF}" != "true" ]]; then
    idpf_installed="true"
  fi

  local driver_active="false"
  if [[ "${idpf_installed}" == "true" ]] || (has_component "idpf" && [[ "${USE_INTREE_IDPF}" == "true" ]]) || has_component "irdma"; then
    driver_active="true"
  fi

  if [[ "${driver_active}" == "true" ]]; then
    run_cmd depmod -a

    local boot_modules=()
    if [[ "${idpf_installed}" == "true" ]] || (has_component "idpf" && [[ "${USE_INTREE_IDPF}" == "true" ]] && ! is_idpf_builtin "${kver}"); then
      boot_modules+=("idpf")
    fi
    if has_component "irdma"; then
      boot_modules+=("irdma" "ib_uverbs" "rdma_ucm")
    fi
    if [[ ${#boot_modules[@]} -gt 0 ]]; then
      local modules_conf
      modules_conf=$(printf '%s\n' "${boot_modules[@]}")
      write_file "/etc/modules-load.d/99-rdma.conf" "${modules_conf}"
    fi
  fi

  write_file "/etc/security/limits.d/99-hpn-toolkit-rdma.conf" "$(cat <<'EOF'
* soft memlock unlimited
* hard memlock unlimited
EOF
)"

  if [[ "${idpf_installed}" == "true" ]]; then
    REBOOT_REQUIRED="true"
    log_warn "idpf kernel driver was installed/updated; skipping live module reload to preserve active network interfaces. Please reboot the VM ('sudo reboot') to activate the updated drivers."
    return 0
  fi

  if [[ "${driver_active}" == "true" ]]; then
    if has_component "irdma"; then
      run_cmd modprobe -r irdma || true
    fi
    run_cmd modprobe -a configfs ib_core ib_uverbs ib_cm iw_cm rdma_cm rdma_ucm ib_umad || true
    if has_component "idpf" && [[ "${USE_INTREE_IDPF}" == "true" ]]; then
      if is_idpf_builtin "${kver}"; then
        log_info "IDPF has been enabled (built-in CONFIG_IDPF=y on kernel ${kver})."
      else
        run_cmd modprobe idpf
        log_info "IDPF has been enabled (in-tree kernel module on kernel ${kver})."
      fi
    fi
    enable_idpf_sriov_fallback
    if has_component "irdma"; then
      run_cmd modprobe irdma
    fi
    if [[ "${DRY_RUN}" == "false" ]] && has_component "irdma" && has_idpf_pci_device; then
      local wait_sec=0
      local found_irdma="false"
      while (( wait_sec < 30 )); do
        if has_irdma_ib_device; then
          found_irdma="true"
          break
        fi
        sleep 1
        wait_sec=$((wait_sec + 1))
      done
      if [[ "${found_irdma}" != "true" ]]; then
        log_warn "Timed out after 30s waiting for an irdma InfiniBand device to appear. Check 'dmesg | grep -iE \"idpf|irdma\"' or reboot the VM ('sudo reboot')."
      fi
    fi
  fi

  if command -v rdma >/dev/null 2>&1 || [[ "${DRY_RUN}" == "true" ]]; then
    run_cmd rdma link || true
  fi
  if command -v ibv_devinfo >/dev/null 2>&1 || [[ "${DRY_RUN}" == "true" ]]; then
    run_cmd ibv_devinfo || true
  fi
}

print_usage_summary() {
  printf '\n======================================================================\n'
  if [[ "${REBOOT_REQUIRED}" == "true" ]]; then
    printf 'HPN Toolkit Setup Complete (Reboot Required)\n'
  else
    printf 'HPN Toolkit Setup Complete\n'
  fi
  printf '======================================================================\n'
  printf '  Distribution : %s (%s)\n' "${OS_SUFFIX}" "${CPU_ARCH}"
  printf '  Project      : %s (location: %s)\n' "${AR_PROJECT}" "${AR_LOCATION}"
  printf '  Repository   : %s\n' "${AR_REPO}"
  printf '  Mode         : %s\n' "$([[ "${DO_INSTALL}" == "true" ]] && printf 'Repo setup + package install' || printf 'Repo setup only (--repo-only)')"
  if [[ "${REBOOT_REQUIRED}" == "true" ]]; then
    printf '\nIMPORTANT: idpf kernel driver was installed/updated. Reboot the VM to\n'
    printf 'activate the updated drivers:\n'
    printf '  sudo reboot\n'
  elif [[ "${DO_INSTALL}" == "false" ]]; then
    local script_inv="$0"
    case "${script_inv}" in
      ""|bash|-bash|sh|-sh|*/bash|*/sh)
        script_inv="./setup_hpntoolkit.sh"
        ;;
    esac
    printf '\nTo install HPN Toolkit packages automatically, re-run without --repo-only:\n'
    printf '  sudo %s --install\n' "${script_inv}"
    printf '\nOr install packages manually via %s:\n' "${PKG_MANAGER}"
    if [[ "${PKG_MANAGER}" == "apt" ]]; then
      printf '  sudo apt-get install -y idpf-dkms %s %s\n' "${IRDMA_PKG}" "${APT_RDMA_PKGS[*]}"
    else
      printf '  sudo dnf install -y --disablerepo="ciq-sigcloud-next*" idpf-dkms %s %s\n' "${IRDMA_PKG}" "${YUM_RDMA_PKGS[*]}"
    fi
  fi
  printf '======================================================================\n'
}

main() {
  parse_args "$@"
  validate_components
  detect_arch
  detect_distro
  resolve_environment
  preflight_checks
  configure_repositories

  if [[ "${DO_INSTALL}" == "true" ]]; then
    install_kernel_drivers
    install_rdmacore
    reload_and_verify_modules
  fi

  print_usage_summary
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
