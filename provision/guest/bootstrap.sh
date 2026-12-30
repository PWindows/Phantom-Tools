#!/usr/bin/env bash
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 && $# == 3 ]] || die "Use as root: bootstrap.sh gatewayIp guestIp hyperv-scsi0-lun1"
cd -- "$(dirname -- "$0")"
gateway=$1
guest=$2
disk=$3
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 && $(dpkg --print-architecture) == amd64 ]] || die "Requires Ubuntu 24.04 amd64"
[[ $(systemd-detect-virt --vm) == microsoft ]] || die "Requires dedicated Hyper-V VM"
python3 - "$gateway" "$guest" <<'PY'
import ipaddress, sys
host, guest = map(ipaddress.IPv4Address, sys.argv[1:])
network = ipaddress.IPv4Network((host, 28), strict=False)
if host != network[1] or guest != network[2] or not network.is_private:
    sys.exit("Host and guest must occupy addresses 1 and 2 of a private /28")
PY
nic=$(ip -j route get "$gateway" | python3 -c 'import json,sys; r,=json.load(sys.stdin); assert r["prefsrc"]==sys.argv[1] and "gateway" not in r; print(r["dev"])' "$guest")
[[ $nic =~ ^[a-zA-Z0-9_.-]+$ ]] || die "Unexpected network interface"
exec 9>/run/lock/phantom-bootstrap.lock
flock -n 9 || die "Another installer is running"
state=/etc/phantom-tools
if [[ ! -f $state/network ]]; then
    for path in /etc/pelican/config.yml /usr/local/bin/wings /etc/docker/daemon.json /etc/systemd/system/wings.service /var/lib/docker; do
        [[ ! -e $path ]] || die "Existing installation at $path"
    done
    install -d -m 700 "$state"
    printf '%s %s %s\n' "$gateway" "$guest" "$nic" > "$state/network.new"
    mv "$state/network.new" "$state/network"
fi
[[ $(<"$state/network") == "$gateway $guest $nic" ]] || die "Provisioning identity changed"
if [[ -e $state/bootstrap-complete ]]; then
    bash ./volume.sh "$disk"
    sha256sum -c "$state/wings.sha256"
    systemctl is-active --quiet phantom-firewall
    systemctl is-active --quiet docker
    exit 0
fi
export DEBIAN_FRONTEND=noninteractive
apt-get -q update
apt-get -qy install ca-certificates curl gnupg uuid-runtime nftables python3-yaml linux-cloud-tools-virtual linux-tools-virtual unattended-upgrades
unattended-upgrade
bash ./volume.sh "$disk"
install -d -m 700 /etc/pelican
install -d -m 755 /usr/local/lib/phantom-tools
install -m 755 firewall.sh /usr/local/lib/phantom-tools/firewall
install -m 755 preflight.sh /usr/local/lib/phantom-tools/preflight
install -m 755 drain.py /usr/local/sbin/phantom-drain
install -m 755 import-config.py /usr/local/sbin/phantom-import-config
cat > /etc/systemd/system/phantom-firewall.service <<'UNIT'
[Unit]
Description=Private Phantom node packet filter
After=local-fs.target
Before=docker.service wings.service
[Service]
Type=oneshot
ExecStart=/usr/local/lib/phantom-tools/firewall
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
install -d /etc/systemd/system/docker.service.d
cat > /etc/systemd/system/docker.service.d/phantom.conf <<'UNIT'
[Unit]
Requires=phantom-firewall.service
After=phantom-firewall.service
UNIT
systemctl daemon-reload
systemctl enable --now phantom-firewall
cat > /etc/ssh/sshd_config.d/00-phantom.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
DisableForwarding yes
AllowUsers *@$gateway
EOF
sshd -t
systemctl reload ssh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fetch() { curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 "$@"; }
install -d -m 755 /etc/apt/keyrings
fetch https://download.docker.com/linux/ubuntu/gpg -o "$tmp/docker.asc"
fingerprint=$(gpg --batch --show-keys --with-colons "$tmp/docker.asc" | awk -F: '$1=="pub"{p=1;next} p && $1=="fpr"{print $10;p=0}')
[[ $fingerprint == 9DC858229FC7DD38854AE2D88D81803C0EBFCD88 ]] || die "Docker repository key mismatch"
install -m 644 "$tmp/docker.asc" /etc/apt/keyrings/phantom-docker.asc
echo 'deb [arch=amd64 signed-by=/etc/apt/keyrings/phantom-docker.asc] https://download.docker.com/linux/ubuntu noble stable' > /etc/apt/sources.list.d/phantom-docker.list
chmod 644 /etc/apt/sources.list.d/phantom-docker.list
apt-get -q update
apt-get -qy install docker-ce docker-ce-cli containerd.io docker-buildx-plugin
systemctl enable --now docker
# Every game inherits a finite parent cgroup even if an operator leaves a
# Panel limit empty. Individual allocations are entered when creating servers.
install -d /etc/docker
cat > /etc/systemd/system/phantom-games.slice <<'UNIT'
[Unit]
Description=Phantom container resource budget
[Slice]
MemoryMax=6G
CPUQuota=350%
TasksMax=4096
UNIT
cat > /etc/docker/daemon.json <<'JSON'
{"cgroup-parent":"phantom-games.slice","exec-opts":["native.cgroupdriver=systemd"],"default-ulimits":{"nproc":{"Name":"nproc","Hard":512,"Soft":512}}}
JSON
dockerd --validate --config-file=/etc/docker/daemon.json
systemctl daemon-reload
systemctl start phantom-games.slice
[[ -z $(docker ps -aq) ]] || die "Unexpected existing containers"
systemctl restart docker
wings_hash=384c869e94ce691474efe4443bfcdd393d7fa648dc4c3fef7ed8121188a60767
fetch https://github.com/pelican/wings/releases/download/v1.0.0/wings_linux_amd64 -o "$tmp/wings"
printf '%s  %s\n' "$wings_hash" "$tmp/wings" | sha256sum -c -
install -m 755 "$tmp/wings" /usr/local/bin/wings
printf '%s  /usr/local/bin/wings\n' "$wings_hash" > "$state/wings.sha256"
cat > /etc/systemd/system/wings.service <<'UNIT'
[Unit]
Description=Pelican Wings
Requires=docker.service phantom-firewall.service
Wants=network-online.target
After=network-online.target docker.service phantom-firewall.service
RequiresMountsFor=/var/lib/pelican/volumes
ConditionPathExists=/etc/pelican/config.yml
StartLimitIntervalSec=0
[Service]
WorkingDirectory=/etc/pelican
UMask=0077
ExecStartPre=/usr/local/lib/phantom-tools/preflight
ExecStart=/usr/local/bin/wings --config /etc/pelican/config.yml
Restart=always
RestartSec=15
LimitNOFILE=4096
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
dpkg-query -W docker-ce containerd.io linux-cloud-tools-virtual > "$state/packages"
touch "$state/bootstrap-complete"
