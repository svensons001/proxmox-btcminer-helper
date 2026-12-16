#!/usr/bin/env bash
set -Eeuo pipefail

# Proxmox VE host helper: create a clean Ubuntu LXC and install the native SV2 miner.
# This script does not copy an existing LXC, install Docker, or start mining.

SCRIPT_NAME=$(basename "$0")
CTID="$(pvesh get /cluster/nextid 2>/dev/null | tr -cd '0-9' || true)"
HOSTNAME="btcminer-sv2"
ROOTFS_STORAGE=""
TEMPLATE_STORAGE="local"
BRIDGE="vmbr0"
CORES=4
MEMORY=4096
SWAP=1024
DISK_GB=32
TEMPLATE=""
SSH_KEY_FILE=""
DEB_URL=""
DEB_SHA256=""

usage() {
  cat <<USAGE
Usage: $SCRIPT_NAME --rootfs-storage ID --ssh-public-key FILE --deb-url HTTPS_URL --deb-sha256 HEX [options]

Required:
  --rootfs-storage ID     Storage with rootdir content (for example local-lvm)
  --ssh-public-key FILE   OpenSSH public key installed for root in the new LXC
  --deb-url HTTPS_URL     HTTPS URL of the amd64 btcminer-sv2 Debian package
  --deb-sha256 HEX        Expected SHA-256 of that exact package

Options:
  --ctid ID               Proxmox container ID (default: next available ID)
  --hostname NAME         Guest hostname (default: btcminer-sv2)
  --template-storage ID   Storage for Ubuntu template (default: local)
  --template FILE         Ubuntu 24.04 amd64 template (default: latest available)
  --bridge NAME           Proxmox bridge (default: vmbr0); guest uses DHCP
  --cores N               CPU cores (default: 4)
  --memory MB             Memory (default: 4096)
  --swap MB               Swap (default: 1024)
  --disk-gb N             Root filesystem size (default: 32 GiB)
  -h, --help              Show this help

The new LXC is unprivileged, has onboot disabled, and only its dashboard is
started. The miner and LAN bridge remain disabled until configured separately.
USAGE
}

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while (($#)); do
  case "$1" in
    --ctid) CTID=${2:?missing value for --ctid}; shift 2 ;;
    --hostname) HOSTNAME=${2:?missing value for --hostname}; shift 2 ;;
    --rootfs-storage) ROOTFS_STORAGE=${2:?missing value for --rootfs-storage}; shift 2 ;;
    --template-storage) TEMPLATE_STORAGE=${2:?missing value for --template-storage}; shift 2 ;;
    --template) TEMPLATE=${2:?missing value for --template}; shift 2 ;;
    --bridge) BRIDGE=${2:?missing value for --bridge}; shift 2 ;;
    --cores) CORES=${2:?missing value for --cores}; shift 2 ;;
    --memory) MEMORY=${2:?missing value for --memory}; shift 2 ;;
    --swap) SWAP=${2:?missing value for --swap}; shift 2 ;;
    --disk-gb) DISK_GB=${2:?missing value for --disk-gb}; shift 2 ;;
    --ssh-public-key) SSH_KEY_FILE=${2:?missing value for --ssh-public-key}; shift 2 ;;
    --deb-url) DEB_URL=${2:?missing value for --deb-url}; shift 2 ;;
    --deb-sha256) DEB_SHA256=${2:?missing value for --deb-sha256}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown option: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || fail "run this script as root on a Proxmox VE host"
for command_name in pct pvesh pvesm pveam ip awk grep sed sha256sum ssh-keygen curl dpkg-deb mktemp; do
  command -v "$command_name" >/dev/null 2>&1 || fail "required command not found: $command_name"
done
[[ $CTID =~ ^[0-9]+$ ]] && ((CTID >= 100)) || fail "invalid container ID: $CTID"
[[ $HOSTNAME =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || fail "invalid DNS hostname: $HOSTNAME"
[[ -n $ROOTFS_STORAGE ]] || fail "--rootfs-storage is required"
[[ -f $SSH_KEY_FILE ]] || fail "SSH public-key file not found: $SSH_KEY_FILE"
if grep -Eq -- '^-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----$' "$SSH_KEY_FILE"; then
  fail "--ssh-public-key must point to a public key, never a private key"
fi
ssh-keygen -lf "$SSH_KEY_FILE" >/dev/null 2>&1 || fail "not a valid OpenSSH public key: $SSH_KEY_FILE"
[[ $DEB_URL == https://* && $DEB_URL != *'@'* && $DEB_URL != *[[:space:]]* ]] || fail "--deb-url must be HTTPS without embedded credentials or whitespace"
[[ $DEB_SHA256 =~ ^[[:xdigit:]]{64}$ ]] || fail "--deb-sha256 must contain exactly 64 hexadecimal characters"
for value_name in CORES MEMORY SWAP DISK_GB; do
  value=${!value_name}
  [[ $value =~ ^[0-9]+$ ]] || fail "$value_name must be a positive integer"
  ((value > 0)) || fail "$value_name must be greater than zero"
done

storage_active_for() {
  local storage_id=$1 content_type=$2
  pvesm status --content "$content_type" | awk -v id="$storage_id" '$1 == id && $3 == "active" { found=1 } END { exit !found }'
}
storage_active_for "$ROOTFS_STORAGE" rootdir || fail "storage $ROOTFS_STORAGE is not active with rootdir content"
storage_active_for "$TEMPLATE_STORAGE" vztmpl || fail "storage $TEMPLATE_STORAGE is not active with vztmpl content"
ip link show dev "$BRIDGE" >/dev/null 2>&1 || fail "network bridge not found: $BRIDGE"
[[ ! -e "/etc/pve/lxc/$CTID.conf" ]] || fail "CTID $CTID already exists; refusing to overwrite it"

if [[ -z $TEMPLATE ]]; then
  TEMPLATE=$(pveam available --section system | awk '$1 == "system" && $2 ~ /^ubuntu-24\.04-standard_.*_amd64\.tar/ { print $2 }' | sort -V | tail -n 1)
fi
[[ $TEMPLATE =~ ^ubuntu-24\.04-standard_.*_amd64\.tar\.(zst|xz|gz)$ ]] || fail "template must be an Ubuntu 24.04 amd64 standard template"
TEMPLATE_PRESENT=1
if ! pveam list "$TEMPLATE_STORAGE" | awk -v suffix="vztmpl/$TEMPLATE" 'index($1, suffix) { found=1 } END { exit !found }'; then
  TEMPLATE_PRESENT=0
fi

PACKAGE_FILE=$(mktemp /var/tmp/btcminer-sv2.XXXXXX.deb)
trap 'rm -f -- "$PACKAGE_FILE"' EXIT
printf 'Downloading and verifying the pinned miner package before creating any guest...\n'
curl --fail --show-error --silent --location --proto '=https' --tlsv1.2 "$DEB_URL" --output "$PACKAGE_FILE"
printf '%s  %s\n' "${DEB_SHA256,,}" "$PACKAGE_FILE" | sha256sum --check --status || fail "package SHA-256 mismatch"
[[ $(dpkg-deb -f "$PACKAGE_FILE" Architecture) == amd64 ]] || fail "downloaded package is not amd64"
[[ $(dpkg-deb -f "$PACKAGE_FILE" Package) == btcminer-sv2 ]] || fail "unexpected Debian package name"

printf '\nPlanned container:\n  CTID: %s\n  Hostname: %s\n  Template: %s (download required: %s)\n  Rootfs storage/size: %s / %s GiB\n  CPU/RAM/swap: %s / %s MiB / %s MiB\n  Network: %s (DHCP)\n  Package SHA-256: %s\n  Privileged: no\n  Proxmox onboot: disabled\n  Mining autostart: disabled\n  Dashboard: loopback-only\n\n' \
  "$CTID" "$HOSTNAME" "$TEMPLATE" "$((1 - TEMPLATE_PRESENT))" "$ROOTFS_STORAGE" "$DISK_GB" "$CORES" "$MEMORY" "$SWAP" "$BRIDGE" "${DEB_SHA256,,}"
read -r -p "Type CREATE-$CTID to create this new LXC: " confirmation
[[ $confirmation == "CREATE-$CTID" ]] || fail "confirmation did not match; nothing created"

if ((TEMPLATE_PRESENT == 0)); then
  printf 'Downloading Ubuntu template %s to %s...\n' "$TEMPLATE" "$TEMPLATE_STORAGE"
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE"
fi

pct create "$CTID" "$TEMPLATE_STORAGE:vztmpl/$TEMPLATE" \
  --hostname "$HOSTNAME" \
  --ostype ubuntu \
  --arch amd64 \
  --unprivileged 1 \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "$ROOTFS_STORAGE:$DISK_GB" \
  --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" \
  --ssh-public-keys "$SSH_KEY_FILE" \
  --onboot 0 \
  --start 1

# Keep any partially-created guest for inspection if installation fails; never
# destroy volumes automatically.
trap 'rc=$?; printf "Provisioning stopped (exit %s). CT %s, if created, was left in place for inspection.\n" "$rc" "$CTID" >&2' ERR
pct push "$CTID" "$PACKAGE_FILE" /tmp/btcminer-sv2.deb --perms 0600

pct exec "$CTID" -- bash -s -- /tmp/btcminer-sv2.deb "${DEB_SHA256,,}" <<'GUEST_INSTALL'
set -Eeuo pipefail
package_file=$1
expected_sha256=$2

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates python3
trap 'rm -f -- "$package_file"' EXIT
printf '%s  %s\n' "$expected_sha256" "$package_file" | sha256sum --check --status
[[ $(dpkg-deb -f "$package_file" Architecture) == amd64 ]] || { echo 'Package is not amd64.' >&2; exit 1; }
[[ $(dpkg-deb -f "$package_file" Package) == btcminer-sv2 ]] || { echo 'Unexpected Debian package name.' >&2; exit 1; }
getent passwd btcminer >/dev/null || useradd --system --home-dir /var/lib/btcminer-sv2 --create-home --shell /usr/sbin/nologin btcminer
apt-get install -y "$package_file"

cat >/etc/systemd/system/btcminer-sv2-ui.service <<'UNIT'
[Unit]
Description=BTC Miner SV2 local dashboard
After=network.target

[Service]
Type=simple
User=btcminer
Group=btcminer
StateDirectory=btcminer-sv2
StateDirectoryMode=0750
Environment=BTCMINER_UI_PORT=8765
ExecStart=/usr/bin/btcminer-sv2-ui
Restart=on-failure
RestartSec=3
KillSignal=SIGINT
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now btcminer-sv2-ui.service
systemctl is-active --quiet btcminer-sv2-ui.service
printf 'Dashboard service installed and active on loopback port 8765. Miner remains stopped.\n'
GUEST_INSTALL

printf '\nCreated and configured CT %s.\n' "$CTID"
printf 'Verify with: pct status %s && pct config %s\n' "$CTID" "$CTID"
printf 'Open the loopback dashboard through SSH tunnel: ssh -L 8765:127.0.0.1:8765 root@<CT-IP>\n'
printf 'The CT onboot flag and miner autostart remain disabled. No Docker containers were installed.\n'
