#!/usr/bin/env bash
set -euo pipefail
volume=/var/lib/pelican/volumes
[[ $(findmnt -nro UUID --mountpoint "$volume") == "$(< /etc/phantom-tools/volume-uuid)" ]] || { echo "Unexpected mounted game volume" >&2; exit 1; }
nft list table inet phantom >/dev/null
# Wings creates this network if absent. Existing bridges must already isolate peers.
networks=$(docker network ls --format '{{.Name}}')
if grep -Fxq pelican_nw <<< "$networks"; then
    docker network inspect pelican_nw | python3 -c '
import json, sys
net, = json.load(sys.stdin)
if (net["Driver"] != "bridge" or net["EnableIPv6"] or
    net["Options"].get("com.docker.network.bridge.enable_icc") != "false"):
    sys.exit("Existing Wings network conflicts with pilot isolation")
'
fi
