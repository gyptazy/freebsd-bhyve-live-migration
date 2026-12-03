#!/bin/sh
# install-live-migration.sh
#
# End-to-end installer for bhyve live migration support in Sylve.
#
# This script:
#   1. Checks prerequisites (FreeBSD 15.x, amd64, /usr/src present)
#   2. Applies the bhyve live migration kernel/userland patch
#   3. Builds and installs the patched vmm.ko, libvmmapi, bhyve, bhyvectl
#   4. Reloads the vmm kernel module
#   5. Provides a brief usage summary
#
# Run as root on each node that will participate in live migrations.
#
# SPDX-License-Identifier: BSD-2-Clause

set -e

##############################################################################
# Helpers
##############################################################################

info()  { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m  %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*"; }
die()   { printf '\033[1;31m[FAIL]\033[0m  %s\n' "$*" >&2; exit 1; }

require_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root."
}

require_freebsd() {
    [ "$(uname -s)" = "FreeBSD" ] || die "This script only supports FreeBSD."
}

require_amd64() {
    [ "$(uname -m)" = "amd64" ] || die "Live migration is currently amd64-only."
}

require_src() {
    [ -d /usr/src/sys ] || die "/usr/src/sys not found. Install the FreeBSD src component first (e.g. freebsd-update fetch install -t src or git clone)."
}

##############################################################################
# Locate the patch file
##############################################################################

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Try a few common locations.
PATCH_FILE=""
for candidate in \
    "${REPO_ROOT}/../freebsd-bhyve-live-migration/patches/bhyve-live-migration-15.1.patch" \
    "${SCRIPT_DIR}/bhyve-live-migration-15.1.patch" \
    "/root/bhyve-live-migration-15.1.patch"
do
    if [ -f "${candidate}" ]; then
        PATCH_FILE="${candidate}"
        break
    fi
done

if [ -z "${PATCH_FILE}" ]; then
    # Try to find it dynamically
    PATCH_FILE="$(find /root /home /tmp -maxdepth 3 -name 'bhyve-live-migration*.patch' 2>/dev/null | head -1)"
fi

if [ -z "${PATCH_FILE}" ]; then
    die "Cannot locate bhyve-live-migration patch file. Place it at /root/bhyve-live-migration-15.1.patch or pass PATCH_FILE=/path/to/patch.patch"
fi

info "Using patch: ${PATCH_FILE}"

##############################################################################
# Checks
##############################################################################

require_root
require_freebsd
require_amd64
require_src

FREEBSD_VERSION="$(uname -r | cut -d. -f1)"
if [ "${FREEBSD_VERSION}" -lt 14 ]; then
    die "FreeBSD 14+ is required. Detected: $(uname -r)"
fi

info "FreeBSD $(uname -r) on $(uname -m) — OK"

##############################################################################
# Back up original binaries
##############################################################################

BACKUPS="
  /boot/kernel/vmm.ko
  /usr/lib/libvmmapi.so.7
  /usr/sbin/bhyve
  /usr/sbin/bhyvectl
"

info "Backing up original binaries (suffixed .stock if not already done)…"
for f in ${BACKUPS}; do
    f="$(echo "${f}" | tr -d ' ')"
    [ -e "${f}" ] || continue
    [ -e "${f}.stock" ] && continue
    cp -p "${f}" "${f}.stock"
    info "  Backed up: ${f} -> ${f}.stock"
done

##############################################################################
# Apply patch
##############################################################################

info "Applying patch to /usr/src…"
cd /usr/src

# Check if already applied (patch --dry-run -R succeeds if already applied)
if patch --dry-run -R -s -p1 < "${PATCH_FILE}" > /dev/null 2>&1; then
    warn "Patch appears to be already applied — skipping patch step."
else
    if patch --dry-run -s -p1 < "${PATCH_FILE}" > /dev/null 2>&1; then
        patch -p1 < "${PATCH_FILE}"
        ok "Patch applied successfully."
    else
        die "Patch does not apply cleanly to /usr/src. Ensure /usr/src matches FreeBSD 15.1 releng."
    fi
fi

##############################################################################
# Refresh installed headers
##############################################################################

info "Refreshing patched headers in /usr/include…"
for h in vmm.h vmm_dev.h vmm_snapshot.h; do
    src="/usr/src/sys/amd64/include/${h}"
    dst="/usr/include/machine/${h}"
    [ -f "${src}" ] || continue
    cmp -s "${src}" "${dst}" || install -m 444 "${src}" "${dst}"
done

src="/usr/src/lib/libvmmapi/vmmapi.h"
dst="/usr/include/vmmapi.h"
[ -f "${src}" ] && { cmp -s "${src}" "${dst}" || install -m 444 "${src}" "${dst}"; }
ok "Headers refreshed."

##############################################################################
# Build
##############################################################################

build_component() {
    name="$1"
    dir="$2"
    info "Building ${name}…"
    make -C "/usr/src/${dir}" -j2 WITH_BHYVE_SNAPSHOT=yes > "/tmp/bhyve-livemig-build-${name}.log" 2>&1 \
        || { die "Build of ${name} failed. See /tmp/bhyve-livemig-build-${name}.log"; }
    ok "${name} built."
}

build_component "vmm kernel module" "sys/modules/vmm"
build_component "libvmmapi"         "lib/libvmmapi"
build_component "bhyve"             "usr.sbin/bhyve"
build_component "bhyvectl"          "usr.sbin/bhyvectl"

##############################################################################
# Install
##############################################################################

install_component() {
    name="$1"
    dir="$2"
    info "Installing ${name}…"
    make -C "/usr/src/${dir}" install WITH_BHYVE_SNAPSHOT=yes > "/tmp/bhyve-livemig-install-${name}.log" 2>&1 \
        || { die "Install of ${name} failed. See /tmp/bhyve-livemig-install-${name}.log"; }
    ok "${name} installed."
}

install_component "libvmmapi"  "lib/libvmmapi"
install_component "bhyve"      "usr.sbin/bhyve"
install_component "bhyvectl"   "usr.sbin/bhyvectl"

# Install vmm.ko manually so it ends up in the kernel directory.
info "Installing vmm.ko…"
VMM_OBJ="/usr/obj/usr/src/amd64.amd64/sys/modules/vmm/vmm.ko"
[ -f "${VMM_OBJ}" ] || VMM_OBJ="$(find /usr/obj -name vmm.ko 2>/dev/null | head -1)"
[ -f "${VMM_OBJ}" ] || die "Cannot locate built vmm.ko under /usr/obj"
install -m 555 "${VMM_OBJ}" /boot/kernel/vmm.ko
rm -f /boot/modules/vmm.ko
kldxref /boot/kernel /boot/modules
ok "vmm.ko installed and kldxref updated."

##############################################################################
# Reload vmm.ko
##############################################################################

info "Reloading vmm kernel module…"
if kldstat -q -m vmm 2>/dev/null; then
    kldunload vmm 2>/dev/null || warn "Could not unload vmm (may be in use by running VMs — reboot required)"
fi
kldload /boot/kernel/vmm.ko && ok "vmm.ko loaded." || warn "kldload failed — please reboot or unload manually."

##############################################################################
# Package tarball for other nodes
##############################################################################

TARBALL="/root/bhyve-stack.tgz"
info "Creating deployment tarball at ${TARBALL}…"
tar -C / -czf "${TARBALL}" \
    boot/kernel/vmm.ko \
    usr/lib/libvmmapi.so.7 \
    usr/sbin/bhyve \
    usr/sbin/bhyvectl \
    usr/include/machine/vmm_dev.h \
    usr/include/vmmapi.h
ok "Tarball created: ${TARBALL}"

##############################################################################
# Verify
##############################################################################

info "Verifying installed binaries…"
for f in /usr/sbin/bhyve /usr/sbin/bhyvectl /boot/kernel/vmm.ko; do
    echo "  $(sha256 -q "${f}" | cut -c1-12)  ${f}"
done

##############################################################################
# Distribute to other nodes (optional)
##############################################################################

if [ -n "${DEST_NODES}" ]; then
    info "Distributing bhyve-stack.tgz to: ${DEST_NODES}"
    for host in ${DEST_NODES}; do
        info "  -> ${host}"
        scp "${TARBALL}" "root@${host}:/root/bhyve-stack.tgz" \
            && ssh "root@${host}" 'cd / && tar xzf /root/bhyve-stack.tgz && kldxref /boot/kernel /boot/modules && (kldunload vmm 2>/dev/null; kldload /boot/kernel/vmm.ko) && echo "done"' \
            && ok "  ${host}: done" \
            || warn "  ${host}: failed — install manually"
    done
fi

##############################################################################
# Summary
##############################################################################

cat <<'EOF'

════════════════════════════════════════════════════════════════
 bhyve live migration installed successfully
════════════════════════════════════════════════════════════════

Quick start (command line):

  # Destination node — start receiver (replace <port> and <args>):
  bhyve -c 2 -m 512M [... same args as source ...] -R 0.0.0.0:24983 <vm-name>

  # Source node — initiate migration:
  bhyvectl --vm=<vm-name> --migrate=<dest-ip>:24983

  # With TLS encryption:
  #   Generate key: openssl rand -hex 32 > /etc/bhyve/mig.key && chmod 600 /etc/bhyve/mig.key
  #   Copy key to destination (same content, same path)
  #   Source: bhyvectl --vm=<vm-name> --migrate=<dest>:24983 --migrate-key=/etc/bhyve/mig.key
  #   Dest:   bhyve ... -o migration.key=/etc/bhyve/mig.key -R 0.0.0.0:24983 <vm-name>

Via Sylve UI:
  Open the VM → "Live Migrate" tab → fill in destination node and port → click "Start Live Migration".

To deploy to other nodes without rebuilding:
  DEST_NODES="node2 node3" sh install-live-migration.sh

════════════════════════════════════════════════════════════════
EOF
