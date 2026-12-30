#!/bin/bash

# Copyright 2026 Google LLC.
# SPDX-License-Identifier: Apache-2.0

###########################################################
# Helper script to build and install the PSM3 RV kernel module
# (iefs-kernel-updates) and a version of libfabric with PSM3 RV
# support on Rocky Linux 8 and Rocky Linux 9 (x86_64).
#
# Usage:
#   ./psm3_libfabric_install.sh [--no-libfabric] [--help]
#
# Options:
#   --no-libfabric  Skip building and installing libfabric.
#   -h, --help      Show this help message and exit.
###########################################################
# To use PSM3 RV/mode 1:
# * Run this script on all VMs.
# * Configure Intel MPI as per your normal workflow.
# * Add the following parameters to the environment (or as mpirun -genv args).
#   For full workload tuning guidance (including PPN-dependent UD credits), see:
#   https://docs.cloud.google.com/cluster-toolkit/docs/setup/configure-mpi-application#use-psm3
#
#   LD_LIBRARY_PATH=/opt/libfabric/lib:$LD_LIBRARY_PATH
#   I_MPI_OFI_LIBRARY_INTERNAL=0
#   I_MPI_OFI_PROVIDER=psm3
#   FI_PROVIDER=psm3
#   FI_PROVIDER_PATH=""
#   PSM3_ALLOW_ROUTERS=1
#   PSM3_HAL=verbs
#   PSM3_RDMA=1
#   IRDMA_TRANSPARENT_UD_QD_OVERRIDE=1
#   IRDMA_SHARED_UD_CREDITS=64
#   PSM3_SEND_REAP_THRESH=1
#   PSM3_ERRCHK_TIMEOUT=2000:2000
#   PSM3_MQ_RNDV_NIC_THRESH=65536
#   PSM3_RV_FR_PAGE_LIST_LEN=256
###########################################################
# Example mpirun command:
# mpirun -np 2 \
#   -ppn 1 \
#   -genv LD_LIBRARY_PATH=/opt/libfabric/lib:$LD_LIBRARY_PATH \
#   -genv I_MPI_OFI_LIBRARY_INTERNAL=0 \
#   -genv I_MPI_OFI_PROVIDER=psm3 \
#   -genv FI_PROVIDER=psm3 \
#   -genv FI_PROVIDER_PATH="" \
#   -genv PSM3_ALLOW_ROUTERS=1 \
#   -genv PSM3_HAL=verbs \
#   -genv PSM3_RDMA=1 \
#   -genv IRDMA_TRANSPARENT_UD_QD_OVERRIDE=1 \
#   -genv IRDMA_SHARED_UD_CREDITS=64 \
#   -genv PSM3_SEND_REAP_THRESH=1 \
#   -genv PSM3_ERRCHK_TIMEOUT=2000:2000 \
#   -genv PSM3_MQ_RNDV_NIC_THRESH=65536 \
#   -genv PSM3_RV_FR_PAGE_LIST_LEN=256 \
#   -hostfile mpihosts \
#   IMB-MPI1 sendrecv -npmin 2 -iter 100
###########################################################

set -euo pipefail
export GIT_TERMINAL_PROMPT=0
export PATH="${PATH:+${PATH}:}/usr/local/sbin:/usr/sbin:/sbin"

readonly LIBFABRIC_VERSION="v2.5.0"
readonly LIBFABRIC_PREFIX="/opt/libfabric"
readonly IEFS_KERNEL_UPDATES_VERSION="c9be17c"
readonly IEFS_CHERRY_PICK_COMMITS=(
  "8c31582ade608d2927d7faddb35d557fe25fa6f7" # PR #9: skip freeing MR cache entries on insert / prefer active
  "18fab5f01e6f32da901e6fbeef8ad1384ee5373e" # PR #11: clear sconn when kref_get_unless_zero() fails
  "ddb545e78a4fcb1eadcd110b7b1e70895c1d5ae9" # PR #13: avoid dereferencing event->element.qp in rv_cq_event()
  "7243eed5bfae3eac4718477addd7621c7045c079" # PR #14: ignore stale QP completions in rv_{rq,sq}_drain_done()
  "ffa1e497d3bbea5adcfebf368fabcdb63f66aa10" # PR #12: check sconn->cm_id before ib_send_cm_dreq()
  "c934ff2b82a05c051ad3168298d39e63a76e35ad" # PR #15: fix races between QP async drain timeout and late drain CQEs
)

readonly OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"

BUILD_LIBFABRIC=true
RV_INSTALL_TEMP_DIR=""
RV_RELOAD_PENDING=false
INSTALLED_KMOD_NEVR=""
INSTALLED_DEVEL_NEVR=""
KVER=""

log_info() { printf '[INFO] %s\n' "$*"; }
log_warn() { printf '[WARN] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: psm3_libfabric_install.sh [OPTIONS]

Build and install the Intel PSM3 Rendezvous (rv) kernel module
(iefs-kernel-updates) and Libfabric with PSM3 RV support into /opt/libfabric.
Supports Rocky Linux 8 and Rocky Linux 9 (x86_64).

Options:
  --no-libfabric   Build and install only the rv kernel module and devel
                   package; skip building and installing libfabric.
  -h, --help       Show this help message and exit.

Environment:
  TMPDIR           Optional directory for temporary build files
                   (otherwise tries /run/user/$(id -u), /tmp, /var/tmp).
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-libfabric) BUILD_LIBFABRIC=false; shift ;;
      -h|--help) usage; exit 0 ;;
      *)
        printf '[ERROR] Unknown option: %s (run with --help for usage).\n' "$1" >&2
        exit 2
        ;;
    esac
  done
}

run_privileged() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

cleanup() {
  local rc=$?
  cd / 2>/dev/null || true
  if [[ -n "${RV_INSTALL_TEMP_DIR}" && -d "${RV_INSTALL_TEMP_DIR}" ]]; then
    log_info "Cleaning up temporary directory ${RV_INSTALL_TEMP_DIR}..."
    rm -rf -- "${RV_INSTALL_TEMP_DIR}"
  fi
  return "${rc}"
}

install_traps() {
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

validate_environment() {
  local arch
  arch="$(uname -m)"
  [[ "${arch}" == "x86_64" ]] || die "Unsupported CPU architecture '${arch}'. Only x86_64 is supported."
  [[ -r "${OS_RELEASE_FILE}" ]] || die "Cannot read ${OS_RELEASE_FILE} to detect OS version."

  local line key val os_id="" os_version_id="" os_pretty_name="" os_major=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" || "${line}" == \#* || "${line}" != *=* ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    val="${val#\"}"; val="${val%\"}"
    val="${val#\'}"; val="${val%\'}"
    case "${key}" in
      ID) os_id="${val}" ;;
      VERSION_ID) os_version_id="${val}" ;;
      PRETTY_NAME) os_pretty_name="${val}" ;;
    esac
  done < "${OS_RELEASE_FILE}"
  os_major="${os_version_id%%.*}"

  if [[ ( "${os_id}" != "rocky" && "${os_id}" != "rhel" ) || ( "${os_major}" != "8" && "${os_major}" != "9" ) ]]; then
    die "Unsupported OS: ${os_pretty_name:-${os_id:-unknown} ${os_version_id}}. Only Rocky Linux 8 and 9 (EL8/EL9) are supported."
  fi

  if [[ "${os_id}" == "rocky" ]]; then
    log_info "Detected ${os_pretty_name:-Rocky Linux ${os_version_id}} (EL${os_major}, ${arch})."
  else
    log_warn "Detected ${os_pretty_name:-${os_id} ${os_version_id}} (EL${os_major}); validated on Rocky Linux 8 and 9."
  fi

  command -v dnf >/dev/null 2>&1 && command -v rpm >/dev/null 2>&1 \
    || die "Required package tools ('dnf' and 'rpm') were not found."
  [[ "$(id -u)" -eq 0 ]] || command -v sudo >/dev/null 2>&1 \
    || die "'sudo' is required when running as a non-root user."

  KVER="$(uname -r)"
  log_info "Running kernel: ${KVER}"

  local kdevel_pkg="kernel-devel-${KVER}"
  if rpm -q "${kdevel_pkg}" >/dev/null 2>&1; then
    [[ -d "/lib/modules/${KVER}/build" ]] || die "${kdevel_pkg} is installed, but /lib/modules/${KVER}/build is missing."
    log_info "Found installed ${kdevel_pkg}."
  else
    log_info "${kdevel_pkg} is not installed; checking availability in configured DNF repos..."
    run_privileged dnf list --available "${kdevel_pkg}" >/dev/null 2>&1 \
      || die "Package '${kdevel_pkg}' is neither installed nor available in enabled DNF repositories. Reboot into an installed kernel or enable the repo providing it."
  fi
}

setup_temp_dir() {
  local candidate probe
  for candidate in "${TMPDIR:-}" "/run/user/$(id -u)" "/tmp" "/var/tmp"; do
    [[ -n "${candidate}" && -d "${candidate}" && -w "${candidate}" ]] || continue
    probe="$(mktemp -p "${candidate}" .rv-exec-check-XXXXXX 2>/dev/null)" || continue
    printf '#!/bin/sh\nexit 0\n' > "${probe}"
    chmod 0700 "${probe}"
    if "${probe}" 2>/dev/null; then
      rm -f -- "${probe}"
      RV_INSTALL_TEMP_DIR="$(mktemp -d -p "${candidate}" -t rv-install-XXXXXXXXXX)"
      mkdir -p "${RV_INSTALL_TEMP_DIR}/rpmtmp"
      cd "${RV_INSTALL_TEMP_DIR}"
      log_info "Working in temporary directory ${RV_INSTALL_TEMP_DIR}"
      return 0
    fi
    rm -f -- "${probe}"
  done
  die "No writable, executable temp directory found (tried TMPDIR, /run/user/$(id -u), /tmp, /var/tmp). Set TMPDIR and retry."
}

install_dependencies() {
  local required_pkgs=(
    git kernel-rpm-macros rpm-build redhat-rpm-config make gcc "kernel-devel-${KVER}"
  )
  if [[ "${BUILD_LIBFABRIC}" == "true" ]]; then
    required_pkgs+=(
      autoconf automake libtool pkgconf-pkg-config libuuid-devel numactl-devel rdma-core-devel
    )
  fi

  local missing_pkgs=() pkg
  for pkg in "${required_pkgs[@]}"; do
    rpm -q "${pkg}" >/dev/null 2>&1 || missing_pkgs+=("${pkg}")
  done

  if [[ "${#missing_pkgs[@]}" -eq 0 ]]; then
    log_info "All required build dependencies are already installed."
    return 0
  fi

  log_info "Installing missing build dependencies: ${missing_pkgs[*]}"
  # Prefer stock OS repos first so slow/unavailable external repos (e.g.,
  # ciq-sigcloud-next, epel) do not stall installs of standard build deps;
  # fall back to all repos if a package is only provided there (e.g., CIQ kernel-devel).
  if ! run_privileged dnf install -y \
    --disablerepo="ciq-sigcloud-next*,epel*" \
    --setopt=skip_if_unavailable=True \
    "${missing_pkgs[@]}"; then
    log_warn "Retrying build dependency install with all configured repositories..."
    run_privileged dnf install -y "${missing_pkgs[@]}"
  fi
}

install_local_rpm() {
  local rpm_path="$1" rpm_nevr="$2"
  if rpm -q "${rpm_nevr}" >/dev/null 2>&1; then
    log_info "Reinstalling existing package ${rpm_nevr}..."
    run_privileged dnf reinstall -y --disablerepo="*" "${rpm_path}"
  else
    log_info "Installing ${rpm_nevr}..."
    run_privileged dnf install -y --disablerepo="*" "${rpm_path}"
  fi
}

build_and_install_rv() {
  log_info "Building and installing iefs-kernel-updates (${IEFS_KERNEL_UPDATES_VERSION})..."
  git clone https://github.com/intel/iefs-kernel-updates.git
  pushd iefs-kernel-updates >/dev/null
  git -c advice.detachedHead=false checkout "${IEFS_KERNEL_UPDATES_VERSION}"

  local commit
  for commit in "${IEFS_CHERRY_PICK_COMMITS[@]}"; do
    git -c user.name="rv-build" -c user.email="rv-build@localhost" cherry-pick "${commit}"
  done

  ./do-update-makerpm.sh -S "${PWD}" -w "${PWD}/tmp"

  local srpms=()
  shopt -s nullglob
  srpms=(tmp/rpmbuild/SRPMS/*.src.rpm)
  shopt -u nullglob
  [[ "${#srpms[@]}" -eq 1 ]] || die "Expected 1 source RPM in tmp/rpmbuild/SRPMS/, found ${#srpms[@]}."

  # Use a fixed buildroot path without %{VERSION} so brp-strip excludes
  # /usr/lib/debug cleanly even when uname -r contains '+' (e.g., CIQ kernels).
  # --nodeps is required because upstream's generated spec lists RHEL-only
  # BuildRequires that may not match Rocky/CIQ package names.
  rpmbuild --rebuild \
    --define "_topdir ${PWD}" \
    --define "_tmppath ${RV_INSTALL_TEMP_DIR}/rpmtmp" \
    --define "buildroot ${PWD}/BUILDROOT/iefs-kernel-updates" \
    --nodeps "${srpms[0]}"

  local kver_mangled="${KVER//-/_}"
  local kmod_rpms=() devel_rpms=()
  shopt -s nullglob
  kmod_rpms=("RPMS/x86_64/kmod-iefs-kernel-updates-${kver_mangled}-"*.x86_64.rpm)
  devel_rpms=("RPMS/x86_64/iefs-kernel-updates-devel-${kver_mangled}-"*.x86_64.rpm)
  shopt -u nullglob
  [[ "${#kmod_rpms[@]}" -eq 1 && "${#devel_rpms[@]}" -eq 1 ]] \
    || die "Expected 1 kmod and 1 devel RPM for ${kver_mangled}, found ${#kmod_rpms[@]} kmod and ${#devel_rpms[@]} devel."

  INSTALLED_KMOD_NEVR="$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "${kmod_rpms[0]}")"
  INSTALLED_DEVEL_NEVR="$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "${devel_rpms[0]}")"

  install_local_rpm "${kmod_rpms[0]}" "${INSTALLED_KMOD_NEVR}"
  install_local_rpm "${devel_rpms[0]}" "${INSTALLED_DEVEL_NEVR}"
  popd >/dev/null
}

build_and_install_libfabric() {
  log_info "Building and installing libfabric (${LIBFABRIC_VERSION}) into ${LIBFABRIC_PREFIX}..."
  git clone --depth 1 --branch "${LIBFABRIC_VERSION}" -c advice.detachedHead=false \
    https://github.com/ofiwg/libfabric.git
  pushd libfabric >/dev/null
  ./autogen.sh
  ./configure --prefix="${LIBFABRIC_PREFIX}" \
    --enable-rxm=yes \
    --enable-rxd=yes \
    --enable-lnx=yes \
    --enable-shm=yes \
    --enable-udp=yes \
    --enable-tcp=yes \
    --enable-verbs=yes \
    --enable-psm3=yes \
    --with-psm3-rv=yes \
    --disable-efa \
    --disable-mrail \
    --disable-xpmem \
    --disable-opx \
    --disable-usnic
  make -j"$(nproc)"
  run_privileged make install
  popd >/dev/null
}

is_module_loaded() {
  grep -qE "^$1[[:space:]]" /proc/modules
}

load_rv_modules() {
  if is_module_loaded rv; then
    log_info "Unloading existing rv module..."
    if ! run_privileged modprobe -r rv; then
      RV_RELOAD_PENDING=true
      log_warn "Failed to unload existing 'rv' module because it is in use; the new package is installed on disk."
    fi
  fi

  local dep_mod
  for dep_mod in rdma_cm rdma_ucm; do
    if ! is_module_loaded "${dep_mod}"; then
      log_info "Loading ${dep_mod} module..."
      run_privileged modprobe "${dep_mod}"
    fi
  done

  if [[ "${RV_RELOAD_PENDING}" != "true" ]]; then
    log_info "Loading rv module..."
    if ! run_privileged modprobe rv; then
      if command -v mokutil >/dev/null 2>&1 \
        && [[ "$(mokutil --sb-state 2>/dev/null || true)" == *"SecureBoot enabled"* ]]; then
        die "Failed to load 'rv' module: Secure Boot is enabled; unsigned out-of-tree modules require Secure Boot disabled or module signing."
      fi
      die "Failed to load the 'rv' kernel module."
    fi
  fi

  command -v udevadm >/dev/null 2>&1 && run_privileged udevadm settle || true
}

verify_installation() {
  log_info "Verifying installation..."

  local pkg
  for pkg in "${INSTALLED_KMOD_NEVR}" "${INSTALLED_DEVEL_NEVR}"; do
    rpm -q "${pkg}" >/dev/null 2>&1 || die "Verification failed: RPM '${pkg}' is not installed."
    log_info "Installed RPM: ${pkg}"
  done

  local mod
  for mod in rdma_cm rdma_ucm rv; do
    is_module_loaded "${mod}" || die "Verification failed: kernel module '${mod}' is not loaded."
  done
  log_info "Loaded RDMA/RV kernel modules: rdma_cm, rdma_ucm, rv."

  if [[ "${RV_RELOAD_PENDING}" != "true" ]]; then
    local loaded_srcver disk_srcver
    loaded_srcver="$(cat /sys/module/rv/srcversion 2>/dev/null || true)"
    disk_srcver="$(modinfo -F srcversion rv 2>/dev/null || true)"
    [[ -n "${loaded_srcver}" && "${loaded_srcver}" == "${disk_srcver}" ]] \
      || die "Verification failed: loaded rv srcversion ('${loaded_srcver}') != on-disk ('${disk_srcver}')."
    log_info "Verified loaded rv srcversion matches on-disk module (${loaded_srcver})."
  fi

  [[ -c /dev/rv ]] || die "Verification failed: character device /dev/rv does not exist."
  local dev_mode
  dev_mode="$(stat -c '%a' /dev/rv)"
  log_info "Device node: $(ls -l /dev/rv)"
  (( (8#${dev_mode} & 8#006) == 6 )) \
    || die "Verification failed: /dev/rv (mode ${dev_mode}) is not readable/writable by non-root users."

  if [[ "${BUILD_LIBFABRIC}" == "true" ]]; then
    local fi_info_bin="${LIBFABRIC_PREFIX}/bin/fi_info"
    [[ -x "${fi_info_bin}" ]] || die "Verification failed: ${fi_info_bin} not found or not executable."

    local fi_ld_path="${LIBFABRIC_PREFIX}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    local fi_ver fi_providers
    fi_ver="$(LD_LIBRARY_PATH="${fi_ld_path}" "${fi_info_bin}" --version)"
    log_info "Installed libfabric:"
    printf '%s\n' "${fi_ver}"

    fi_providers="$(LD_LIBRARY_PATH="${fi_ld_path}" "${fi_info_bin}" -l)"
    grep -q '^psm3:' <<< "${fi_providers}" && grep -q '^verbs:' <<< "${fi_providers}" \
      || die "Verification failed: expected 'psm3' and 'verbs' providers in ${fi_info_bin} -l."
    log_info "Verified libfabric provides 'psm3' and 'verbs'."

    if compgen -G "/sys/class/infiniband/*" >/dev/null && [[ "${RV_RELOAD_PENDING}" != "true" ]]; then
      local psm3_info
      if psm3_info="$(LD_LIBRARY_PATH="${fi_ld_path}" PSM3_HAL=verbs PSM3_RDMA=1 PSM3_ALLOW_ROUTERS=1 "${fi_info_bin}" -p psm3 2>&1)" \
        && grep -q 'provider: psm3' <<< "${psm3_info}"; then
        log_info "Verified '${fi_info_bin} -p psm3' detects RDMA fabric with RV enabled."
      else
        log_warn "'${fi_info_bin} -p psm3' did not detect an active RDMA fabric with RV enabled (expected if the RDMA interface has no IP configured yet)."
        printf '%s\n' "${psm3_info}" >&2
      fi
    fi
  fi
}

main() {
  parse_args "$@"
  install_traps
  validate_environment
  setup_temp_dir
  install_dependencies
  build_and_install_rv
  if [[ "${BUILD_LIBFABRIC}" == "true" ]]; then
    build_and_install_libfabric
  fi
  load_rv_modules
  verify_installation

  if [[ "${RV_RELOAD_PENDING}" == "true" ]]; then
    log_warn "Installation finished on disk, but the previously loaded 'rv' module could not be unloaded."
    log_warn "Stop processes using /dev/rv and run 'sudo modprobe -r rv && sudo modprobe rv' (or reboot)."
  else
    log_info "Installation complete!"
  fi
}

main "$@"
