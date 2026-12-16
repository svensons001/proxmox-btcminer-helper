# Proxmox BTC Miner LXC Helper

A self-hosted Proxmox VE helper that creates a clean, unprivileged Ubuntu 24.04 LXC for the native BTC Miner SV2 Linux package. It does not clone the existing mining LXC, install Docker, migrate Docker containers, or copy runtime data.

This is an independently maintained helper script, not an official Proxmox VE or community-scripts project.

For an amd64 Docker-based alternative, see the [BTC Miner x86_64 Container](https://github.com/svensons001/BTCMiner-x86_64-Container). This helper remains a native-LXC workflow and does not install Docker.

## What it creates

- Ubuntu 24.04 amd64 standard LXC template
- 4 CPU cores, 4096 MiB RAM, 1024 MiB swap, and a 32 GiB root filesystem by default
- Unprivileged container with DHCP on the selected Proxmox bridge
- SSH public-key access supplied by the operator
- A native Debian package installed only after its HTTPS download matches a supplied SHA-256 digest
- A systemd-managed web dashboard bound by the application to 127.0.0.1:8765
- Mining autostart disabled; the helper does not start the miner
- Proxmox onboot disabled; the created CT is started for initial verification

The optional LAN control bridge is not enabled. The dashboard can be reached with an SSH tunnel, or a separately reviewed network bridge can be configured later.

## Requirements

Run as root in a Proxmox VE shell. The host needs an active storage with `vztmpl` content for the Ubuntu template, an active storage with `rootdir` content for the LXC disk, and the selected Linux bridge. Provide an OpenSSH public-key file and a published amd64 Debian package URL with its independently recorded SHA-256. Do not put credentials in the URL.

The repository intentionally does not include a miner package, an LXC backup, private configuration, credentials, wallet material, pool-specific settings, worker names, logs, or mining data. Once the application package has a GitHub Release, use that release asset URL and digest here.

## Usage

From the Proxmox host shell, after the helper project is made available there:

    chmod +x create-btcminer-lxc.sh
    ./create-btcminer-lxc.sh \
      --rootfs-storage local-lvm \
      --ssh-public-key /root/.ssh/authorized-keys/miner.pub \
      --deb-url https://github.com/OWNER/REPOSITORY/releases/download/VERSION/btcminer-sv2_VERSION_amd64.deb \
      --deb-sha256 REPLACE_WITH_64_HEX_CHARACTERS

Choose the correct storage and SSH public-key path for your own host. The helper discovers the newest available Ubuntu 24.04 amd64 template and downloads the application package to a temporary file on the Proxmox host. It checks the SHA-256, Debian package name, and architecture before showing the plan or creating a guest. It then requires typing CREATE followed by the proposed CTID and refuses to overwrite an existing CTID. If package setup fails after creation, it leaves the CT in place for inspection; it never destroys a container or volume automatically.

Optional overrides include `--ctid`, `--hostname`, `--template-storage`, `--template`, `--bridge`, `--cores`, `--memory`, `--swap`, and `--disk-gb`. Run `./create-btcminer-lxc.sh --help` for the complete list.

## Verify and access

On the Proxmox host:

    pct status CTID
    pct config CTID
    pct exec CTID -- systemctl status btcminer-sv2-ui.service
    pct exec CTID -- systemctl is-enabled btcminer-sv2-autostart.service

The expected state is a running CT, an active dashboard service, mining not started, and the separate miner autostart unit disabled. Because the dashboard listens only on guest loopback, open an SSH tunnel from a machine that can SSH to the CT:

    ssh -L 8765:127.0.0.1:8765 root@CT_IP

Then browse to http://127.0.0.1:8765 on that same machine. Do not expose dashboard or control ports to the Internet.

## Scope and license

The MIT license in this repository applies only to the original helper script and documentation authored for this project. The BTC Miner package, Proxmox VE, Ubuntu, and all other third-party components remain governed by their own licenses. The helper script does not imply official Proxmox support or that CPU mining is economically useful.