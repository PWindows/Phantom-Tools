#!/usr/bin/env bash
# Offline, inside the builder's Debian chroot. The builder owns package pins,
# cloud-init/host-key cleanup, the final disk inspection and release signature.
set -euo pipefail
umask 022
base=/usr/local/lib/phantom-tools
units=/usr/lib/systemd/system
state=/etc/phantom-tools
cd "$base/guest"
. /etc/os-release
[[ $EUID == 0 && $# == 1 && $ID == debian && $VERSION_ID == 13 && $(dpkg --print-architecture) == amd64 ]]
[[ $1 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
[[ -x /usr/local/bin/wings && ! -e $state && ! -e /etc/pelican/config.yml && ! -e /etc/docker/daemon.json ]]
for tool in nft iptables ip6tables ip modprobe uuidgen mkfs.ext4 blkid wipefs cmp sudo netplan cloud-init sshd docker dockerd containerd runuser udevadm; do
    command -v "$tool" >/dev/null
done
python3 -IB -c 'import yaml'
chown root:root "$base" "$base/guest" ./*.py ./*.sh
chmod 755 "$base" "$base/guest" ./*.sh
chmod 644 ./*.py
install -d -m 700 "$state" /etc/pelican
install -d -m 755 /etc/docker /usr/local/sbin /etc/ssh/sshd_config.d
printf '%s\n' "$1" > "$state/image-version"
install -m 755 firewall.sh "$base/firewall"
install -m 755 preflight.sh "$base/preflight"
install -m 755 drain.py /usr/local/sbin/phantom-drain
install -m 755 import-config.py /usr/local/sbin/phantom-import-config
cat > /etc/ssh/sshd_config.d/00-phantom.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
DisableForwarding yes
AuthenticationMethods publickey
AllowUsers phantom
EOF
# The locked, key-only phantom account comes from NoCloud. The host uses
# noninteractive root commands for activation, configuration and drain.
printf '%s\n' 'phantom ALL=(root) NOPASSWD: ALL' > /etc/sudoers.d/90-phantom
chmod 440 /etc/sudoers.d/90-phantom
visudo -c >/dev/null
cat > /etc/docker/daemon.json <<'EOF'
{"cgroup-parent":"phantom-games.slice","exec-opts":["native.cgroupdriver=systemd"],"iptables":true,"default-ulimits":{"nproc":{"Name":"nproc","Hard":512,"Soft":512}}}
EOF
cat > "$units/phantom-games.slice" <<'EOF'
[Unit]
Description=Phantom container resource budget
[Slice]
MemoryAccounting=yes
CPUAccounting=yes
TasksAccounting=yes
CPUQuota=350%
TasksMax=4096
EOF
cat > "$units/phantom-firewall.service" <<'EOF'
[Unit]
Description=Private Phantom node packet filter
Wants=network-online.target
After=local-fs.target network-online.target nftables.service
Before=containerd.service docker.service wings.service
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -IB /usr/local/lib/phantom-tools/guest/membrane.py firewall
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
# A vendor unit can be masked in /etc. Installing Wings in /etc would make
# systemctl mask fail. Only the configuration importer enables Wings.
cat > "$units/wings.service" <<'EOF'
[Unit]
Description=Pelican Wings
Requires=docker.service
After=docker.service
ConditionPathExists=/etc/pelican/config.yml
StartLimitIntervalSec=0
[Service]
WorkingDirectory=/etc/pelican
UMask=0077
ExecStartPre=/usr/bin/python3 -IB /usr/local/lib/phantom-tools/guest/membrane.py check
ExecStartPre=/usr/local/lib/phantom-tools/preflight
ExecStart=/usr/local/bin/wings --config /etc/pelican/config.yml
Restart=always
RestartSec=15
LimitNOFILE=4096
[Install]
WantedBy=multi-user.target
EOF
for service in containerd docker wings; do
    dir=/etc/systemd/system/$service.service.d
    install -d -m 755 "$dir"
    cat > "$dir/phantom.conf" <<'EOF'
[Unit]
Requires=phantom-firewall.service phantom-games.slice
BindsTo=var-lib-pelican-volumes.mount
After=phantom-firewall.service phantom-games.slice var-lib-pelican-volumes.mount
EOF
    if [[ $service != wings ]]; then
        cat >> "$dir/phantom.conf" <<'EOF'
[Service]
ExecStartPre=/usr/bin/python3 -IB /usr/local/lib/phantom-tools/guest/membrane.py check
EOF
    fi
done
# Always target the offline root, even when the builder exposes a bus.
runtime=(docker.service docker.socket containerd.service wings.service)
systemctl --root=/ disable "${runtime[@]}"
systemctl --root=/ mask "${runtime[@]}"
for unit in "${runtime[@]}"; do
    [[ $(readlink "/etc/systemd/system/$unit") == /dev/null ]]
done
systemctl --root=/ enable ssh.service systemd-networkd.service systemd-networkd-wait-online.service
# Use the package's actual unit names. Device-triggered static units are
# started by udev, and do not have an [Install] section.
mapfile -t integration < <(dpkg-query -L hyperv-daemons | grep -Ei '/systemd/system/[^/]*(kvp|vss)[^/]*\.service$')
[[ ${#integration[@]} -ge 2 ]] || { echo "Missing Hyper-V KVP or VSS service" >&2; exit 1; }
for file in "${integration[@]}"; do
    if grep -q '^\[Install\]' "$file"; then systemctl --root=/ enable "${file##*/}"; fi
done
python3 -IB "$base/guest/membrane.py" seal
