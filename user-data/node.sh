#!/bin/bash
# Copyright 2026 Karim Akacem
# SPDX-License-Identifier: Apache-2.0

# Robinhood Chain node initialization (Arbitrum Nitro, Docker Pattern B).
#
# Protocol-level setup only — no client version/flags live here. The Nitro
# image tag, the per-network chain-config/genesis/feed URLs and the hashes of
# the chain files come from the configuration marker
# (/opt/blueprints/configurations/$CLIENT_CONFIG), read below as the single
# source of truth. node.sh branches on BC_NETWORK:
#   mainnet : chainId 4663,  L1 = Ethereum mainnet,  custom genesis, no blob proxy
#   testnet : chainId 46630, L1 = Ethereum Sepolia,  no genesis,     blob proxy on
#
# Host layout:
#   /data/nitro          chain data only, mounted at /data in the container and
#                        owned by the image's non-root user (mode 750)
#   /data/nitro/nitro    Nitro's database directory (l2chaindata, arbitrumdata, wasm)
#   /data/nitro-config   chain-info.json (+ genesis.json on mainnet), owned by
#                        root and mounted read-only at /config

set -euo pipefail

echo "Starting Robinhood Chain node setup..."

# Source environment variables written by the framework
source /etc/cdk_environment

# --- Validate required variables (fail closed) ---
if [ -z "${BC_NETWORK:-}" ]; then
    echo "ERROR: BC_NETWORK is not set" >&2
    exit 1
fi
if [ -z "${CLIENT_CONFIG:-}" ]; then
    echo "ERROR: CLIENT_CONFIG is not set" >&2
    exit 1
fi
if [ -z "${ROBINHOOD_L1_RPC_URL:-}" ] || [ "${ROBINHOOD_L1_RPC_URL}" = "https://your-ethereum-l1-rpc-url" ]; then
    echo "ERROR: ROBINHOOD_L1_RPC_URL is not set or still has the placeholder value" >&2
    exit 1
fi
if [ -z "${ROBINHOOD_L1_BEACON_URL:-}" ] || [ "${ROBINHOOD_L1_BEACON_URL}" = "https://your-ethereum-l1-beacon-url" ]; then
    echo "ERROR: ROBINHOOD_L1_BEACON_URL is not set or still has the placeholder value" >&2
    exit 1
fi

case "$BC_NETWORK" in
    mainnet|testnet) ;;
    *) echo "ERROR: unsupported BC_NETWORK '$BC_NETWORK' (expected 'mainnet' or 'testnet')" >&2; exit 1 ;;
esac

# Ports are fixed: the security group and the HA health check take them from
# package.json, so they are not configurable here.
RPC_PORT=8547
WS_PORT=8548
METRICS_PORT=6070

DATA_DIR=/data/nitro
DB_DIR="$DATA_DIR/nitro"
CONFIG_DIR=/data/nitro-config

# --- Get EC2 internal IP (RPC/WS bind here, never 0.0.0.0) ---
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
EC2_INTERNAL_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)
if [ -z "$EC2_INTERNAL_IP" ]; then
    echo "ERROR: could not resolve EC2 internal IP from IMDS" >&2
    exit 1
fi
echo "EC2 Internal IP: $EC2_INTERNAL_IP"
echo "Network: $BC_NETWORK"
echo "Client Configuration: $CLIENT_CONFIG"

# --- Read the configuration marker (single source of truth) ---
CONFIG_FILE="/opt/blueprints/configurations/${CLIENT_CONFIG}"
if [ ! -f "$CONFIG_FILE" ]; then
    echo "ERROR: configuration marker not found: $CONFIG_FILE" >&2
    exit 1
fi

cfg() {
    # Read a "key: value" scalar from the YAML marker (quotes optional).
    grep -E "^$1:" "$CONFIG_FILE" | head -n1 | sed -E "s/^$1:[[:space:]]*\"?([^\"]+)\"?.*/\1/"
}

NITRO_IMAGE="$(cfg nitro_image)"
HTTP_API="$(cfg http_api)"
WS_API="$(cfg ws_api)"
if [ -z "$NITRO_IMAGE" ] || [ "$NITRO_IMAGE" = "latest" ] || printf '%s' "$NITRO_IMAGE" | grep -q ':latest$'; then
    echo "ERROR: nitro_image must be a pinned immutable tag (got '$NITRO_IMAGE')" >&2
    exit 1
fi

# --- Install Docker if not present (host is Ubuntu 24.04) ---
# Idempotent: skips the apt repo setup when docker is already on PATH, so a
# re-run (or a boot where the AMI already ships docker) is a no-op.
if ! command -v docker &> /dev/null; then
    echo "Installing Docker (Ubuntu)..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y ca-certificates curl
    install -m 0755 -d /etc/apt/keyrings
    if [ ! -f /etc/apt/keyrings/docker.asc ]; then
        curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
    fi
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
    echo "Docker is already installed"
fi
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'DOCKER_EOF'
{
  "log-driver": "syslog",
  "log-opts": {
    "syslog-address": "unixgram:///dev/log",
    "tag": "{{.Name}}"
  }
}
DOCKER_EOF
systemctl enable docker
systemctl restart docker

# bcuser starts the container through systemd. Docker group membership is
# root-equivalent on this host; the node process itself runs as the image's
# own non-root user (see below).
usermod -aG docker bcuser
chown bcuser:bcuser /data
chown -R bcuser:bcuser /home/bcuser
install -d -m 0755 -o root -g root "$CONFIG_DIR"
mkdir -p "$DATA_DIR"

# --- Pull the pinned image (with retries) ---
# Pulled before the data directory is set up: its ownership comes from the
# user the image runs as.
echo "Pulling ${NITRO_IMAGE} ..."
pulled=""
for attempt in 1 2 3 4 5; do
    if docker pull "${NITRO_IMAGE}"; then
        pulled=1
        break
    fi
    echo "Pull attempt ${attempt} failed; retrying in 15s..."
    sleep 15
done
if [ -z "$pulled" ]; then
    echo "ERROR: could not pull ${NITRO_IMAGE}" >&2
    exit 1
fi
NITRO_UID="$(docker run --rm --entrypoint id "${NITRO_IMAGE}" -u)"
NITRO_GID="$(docker run --rm --entrypoint id "${NITRO_IMAGE}" -g)"
if ! [[ "$NITRO_UID" =~ ^[0-9]+$ ]] || [ "$NITRO_UID" -eq 0 ]; then
    echo "ERROR: ${NITRO_IMAGE} must run as a non-root user (got uid '${NITRO_UID}')" >&2
    exit 1
fi
echo "Nitro image runs as uid ${NITRO_UID}, gid ${NITRO_GID}"

# --- Download network chain config (+ genesis on mainnet), hash-checked ---
if [ "$BC_NETWORK" = "mainnet" ]; then
    CHAIN_INFO_URL="$(cfg mainnet_chain_info_url)"
    CHAIN_INFO_SHA256="$(cfg mainnet_chain_info_sha256)"
    GENESIS_URL="$(cfg mainnet_genesis_url)"
    GENESIS_SHA256="$(cfg mainnet_genesis_sha256)"
    FEED_URL="$(cfg mainnet_feed_url)"
    DELAYED_FEED_URL="$(cfg mainnet_delayed_feed_url)"
    SEQUENCER_URL="$(cfg mainnet_sequencer_url)"
else
    CHAIN_INFO_URL="$(cfg testnet_chain_info_url)"
    CHAIN_INFO_SHA256="$(cfg testnet_chain_info_sha256)"
    GENESIS_URL=""
    GENESIS_SHA256=""
    FEED_URL="$(cfg testnet_feed_url)"
    DELAYED_FEED_URL=""
    SEQUENCER_URL="$(cfg testnet_sequencer_url)"
fi

# download_verified <url> <sha256> <dest>: download to a temp file and move it
# into place only if its SHA-256 matches the pinned hash.
download_verified() {
    local url=$1 want=$2 dest=$3 tmp got
    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]]; then
        echo "ERROR: no valid SHA-256 pinned for $url in $CONFIG_FILE" >&2
        return 1
    fi
    tmp="$(mktemp "${dest}.XXXXXX")"
    echo "Downloading $url ..."
    curl -fsSL --retry 5 --retry-delay 5 --retry-connrefused -o "$tmp" "$url"
    got="$(sha256sum "$tmp" | cut -d' ' -f1)"
    if [ "$got" != "$want" ]; then
        rm -f "$tmp"
        echo "ERROR: SHA-256 mismatch for $url: got $got, expected $want." >&2
        echo "ERROR: Robinhood may have republished the file. Check the change, then update the hash in the configuration file." >&2
        return 1
    fi
    chmod 0644 "$tmp"
    mv -f "$tmp" "$dest"
}

download_verified "$CHAIN_INFO_URL" "$CHAIN_INFO_SHA256" "$CONFIG_DIR/chain-info.json"
GENESIS_ARG=""
if [ -n "$GENESIS_URL" ]; then
    download_verified "$GENESIS_URL" "$GENESIS_SHA256" "$CONFIG_DIR/genesis.json"
    GENESIS_ARG="--init.genesis-json-file /config/genesis.json"
fi

# Older versions of this blueprint kept these files in the data directory.
rm -f "$DATA_DIR/chain-info.json" "$DATA_DIR/genesis.json"

# --- L1 RPC preflight (fail fast, before a restore that can take hours) ---
# 1. The endpoint must be on the parent chain named in chain-info.json
#    (Ethereum mainnet for mainnet, Sepolia for testnet).
# 2. On a fresh node, it must serve eth_getLogs about L1_HISTORY_DAYS back:
#    after a snapshot restore Nitro replays the inbox from the snapshot's date,
#    and pruned endpoints refuse that ("Archive requests require a personal
#    token", "pruned history unavailable"). The probe reads the rollup's
#    Sequencer Inbox logs over a short range. An error fails setup; an empty
#    result passes with a warning, since it can't prove the history either way.
L1_HISTORY_DAYS=30
l1_preflight() {
    local check_history=$1
    L1_URL="$ROBINHOOD_L1_RPC_URL" CHAIN_INFO="$CONFIG_DIR/chain-info.json" \
    CHECK_HISTORY="$check_history" HISTORY_DAYS="$L1_HISTORY_DAYS" python3 - <<'PREFLIGHT_EOF'
import json, os, sys, time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

url = os.environ["L1_URL"]
info = json.load(open(os.environ["CHAIN_INFO"]))[0]
want_chain = int(info["parent-chain-id"])
inbox = info["rollup"]["sequencer-inbox"]

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last = None
    for attempt in range(5):
        try:
            req = Request(url, data=body, headers={"Content-Type": "application/json", "User-Agent": "robinhood-node-preflight/1.0"})
            with urlopen(req, timeout=20) as r:
                reply = json.loads(r.read())
        except HTTPError as e:
            with e:
                detail = e.read(300).decode("utf-8", "replace").strip()
            last = f"HTTP {e.code} {detail}".strip()
            if e.code != 429 and e.code < 500:
                return None, last
            # 429 and 5xx are retried: free endpoints rate-limit.
            time.sleep(2 ** attempt)
            continue
        except Exception as e:
            last = str(e)
            time.sleep(2 ** attempt)
            continue
        if "error" in reply:
            return None, reply["error"].get("message", str(reply["error"]))
        return reply.get("result"), None
    return None, f"no answer after retries: {last}"

def fail(msg):
    print(f"ERROR: L1 preflight: {msg}", file=sys.stderr)
    sys.exit(1)

chain, err = rpc("eth_chainId", [])
if err:
    fail(f"eth_chainId failed on ROBINHOOD_L1_RPC_URL: {err}")
if int(chain, 16) != want_chain:
    fail(f"ROBINHOOD_L1_RPC_URL is on chain {int(chain, 16)}, but this network's parent chain is {want_chain}")
print(f"L1 preflight: ROBINHOOD_L1_RPC_URL is on parent chain {want_chain}")

if os.environ["CHECK_HISTORY"] != "true":
    sys.exit(0)

head, err = rpc("eth_blockNumber", [])
if err:
    fail(f"eth_blockNumber failed: {err}")
start = max(int(head, 16) - int(os.environ["HISTORY_DAYS"]) * 7200, 0)
logs, err = rpc("eth_getLogs", [{"address": inbox, "fromBlock": hex(start), "toBlock": hex(start + 499)}])
if err:
    fail(f"ROBINHOOD_L1_RPC_URL refused eth_getLogs for L1 blocks {start}-{start + 499} "
         f"(about {os.environ['HISTORY_DAYS']} days back): {err}. Nitro needs this history to "
         "catch up after a snapshot restore; use an endpoint that serves older logs (see the README).")
if logs:
    print(f"L1 preflight: historical eth_getLogs OK ({len(logs)} Sequencer Inbox logs at L1 block {start})")
else:
    print(f"WARNING: L1 preflight: no Sequencer Inbox logs in L1 blocks {start}-{start + 499}; "
          "history availability not proven", file=sys.stderr)
PREFLIGHT_EOF
}
if [ -z "$(find "$DATA_DIR" -maxdepth 3 -type d -name l2chaindata 2>/dev/null)" ]; then
    l1_preflight true
else
    l1_preflight false
fi

# --- Snapshot restore -------------------------------------------------------
# A fresh node that syncs from genesis must read the rollup's genesis assertion
# from historical L1 logs. Pruned/public L1 endpoints do NOT retain that
# history ("pruned history unavailable" -> ASSERTION_NOT_EXIST), so a
# from-genesis sync requires an archive-grade L1 endpoint. Restoring from a
# pruned-full-node snapshot avoids genesis validation entirely and works with
# an ordinary (free) L1 endpoint. Two sources are supported:
#
#   1. Blockchain Snapshots on AWS (mainnet only), with
#      SNAPSHOT_ENABLED="true" and SNAPSHOT_PROVIDER="blockchain-snapshots".
#      The framework's helper restores the latest snapshot from the Region's
#      S3 bucket before the node starts. Needs a Node Runners checkout from
#      4 December 2026 or later (aws-blockchain-node-runners#416) and an S3
#      gateway VPC endpoint; see the README.
#   2. Offchain Labs' snapshots, with ROBINHOOD_SNAPSHOT_URL. Nitro downloads
#      and initializes from it on first start (--init.url).
#
# Either is applied only on a fresh database (skipped once the chain db exists).
USE_BLOCKCHAIN_SNAPSHOTS=""
if [ "${SNAPSHOT_ENABLED:-false}" = "true" ] && [ "${SNAPSHOT_PROVIDER:-}" = "blockchain-snapshots" ]; then
    USE_BLOCKCHAIN_SNAPSHOTS=1
fi

if [ -n "$USE_BLOCKCHAIN_SNAPSHOTS" ]; then
    SNAPSHOT_HELPER=/opt/assets/common/blockchain-snapshots.sh
    if [ ! -f "$SNAPSHOT_HELPER" ]; then
        echo "ERROR: SNAPSHOT_PROVIDER=blockchain-snapshots needs a Node Runners version with Blockchain Snapshots on AWS support ($SNAPSHOT_HELPER not found)." >&2
        echo "ERROR: update Node Runners, or unset SNAPSHOT_PROVIDER and use ROBINHOOD_SNAPSHOT_URL instead." >&2
        exit 1
    fi
    if [ -n "${ROBINHOOD_SNAPSHOT_URL:-}" ]; then
        echo "SNAPSHOT_PROVIDER=blockchain-snapshots is set; ignoring ROBINHOOD_SNAPSHOT_URL"
    fi
    # The helper runs the download as bcuser and creates the output directory,
    # so bcuser must own its parent for the duration of the restore.
    chown bcuser:bcuser "$DATA_DIR"
    # Stops setup (set -e) if the restore fails, instead of syncing from
    # genesis; the bootstrap retries on the next boot.
    bash "$SNAPSHOT_HELPER" "$DB_DIR"

    # Nitro expects l2chaindata directly under $DB_DIR. If the archive holds
    # the database one or two levels down (e.g. nitro/l2chaindata), move it
    # up. Renames on the same file system, so this is quick.
    if [ ! -d "$DB_DIR/l2chaindata" ]; then
        found="$(find "$DB_DIR" -mindepth 2 -maxdepth 3 -type d -name l2chaindata -print -quit)"
        if [ -z "$found" ]; then
            echo "ERROR: the restored snapshot has no l2chaindata directory under $DB_DIR. Contents:" >&2
            find "$DB_DIR" -maxdepth 2 >&2
            exit 1
        fi
        src="$(dirname "$found")"
        echo "Moving the restored database from $src to $DB_DIR"
        find "$src" -mindepth 1 -maxdepth 1 -exec mv -t "$DB_DIR" {} +
        while [ "$src" != "$DB_DIR" ]; do
            rmdir "$src"
            src="$(dirname "$src")"
        done
    fi
fi

INIT_URL_ARG=""
# Offchain Labs snapshots: use the snapshot DIRECTORY URL with a trailing
# slash, e.g.
#   https://robinhood-snapshots.offchainlabs.com/robinhood%20chain/2026-10-09-3d32b936/
# Nitro then reads <dir>/.manifest.txt, downloads every part, verifies each
# checksum, joins them and extracts. Snapshots are split into ~500 GB parts
# (mainnet is two: pruned.tar.part0000 + part0001). Pointing --init.url at a
# single part file is a trap: each part has its own .sha256, so Nitro accepts
# part0000 as a complete archive and fails extracting it with "unexpected EOF".
# A part-file URL is therefore rewritten to its directory below.
# Disk: the restore needs ~2x the snapshot size free (parts + joined archive).
if [ -z "$USE_BLOCKCHAIN_SNAPSHOTS" ] && [ -n "${ROBINHOOD_SNAPSHOT_URL:-}" ] \
   && [ -z "$(find "$DATA_DIR" -maxdepth 3 -type d -name l2chaindata 2>/dev/null)" ]; then
    case "${ROBINHOOD_SNAPSHOT_URL}" in
        *.tar.part[0-9][0-9][0-9][0-9])
            ROBINHOOD_SNAPSHOT_URL="${ROBINHOOD_SNAPSHOT_URL%/*}/"
            echo "ROBINHOOD_SNAPSHOT_URL pointed at one snapshot part; using its directory: ${ROBINHOOD_SNAPSHOT_URL}"
            ;;
    esac
    echo "Will restore from snapshot: ${ROBINHOOD_SNAPSHOT_URL}"
    # systemd treats '%' as a specifier in unit files, so a URL-encoded path
    # (e.g. the %20 spaces in the snapshot key) must have '%' escaped to '%%'.
    SNAPSHOT_URL_SYSTEMD=$(printf '%s' "${ROBINHOOD_SNAPSHOT_URL}" | sed 's/%/%%/g')
    INIT_URL_ARG="--init.url=${SNAPSHOT_URL_SYSTEMD}"
fi

# --- Data directory ownership ---
# Only the image's user can read or write the chain data.
chown -R "${NITRO_UID}:${NITRO_GID}" "$DATA_DIR"
chmod 0750 "$DATA_DIR"

# --- Testnet-only: beacon blob proxy (beacon first, Blockscout fallback) ---
# Mainnet talks to its real Ethereum-mainnet beacon directly.
BEACON_URL_FOR_NITRO="$ROBINHOOD_L1_BEACON_URL"
if [ "$BC_NETWORK" = "testnet" ]; then
    echo "Installing testnet beacon blob proxy..."
    install -m 0755 /opt/blueprints/user-data/common/blob-proxy.py /usr/local/bin/blob-proxy.py
    cat > /etc/systemd/system/blob-proxy.service <<'PROXY_EOF'
[Unit]
Description=Robinhood testnet beacon blob proxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=bcuser
Group=bcuser
Restart=always
RestartSec=5
EnvironmentFile=/etc/cdk_environment
ExecStart=/usr/bin/python3 /usr/local/bin/blob-proxy.py 3500
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
PROXY_EOF
    systemctl daemon-reload
    systemctl enable blob-proxy.service
    # restart, not start: a re-run must pick up a changed proxy or unit
    systemctl restart blob-proxy.service
    # Nitro reaches the proxy over host networking.
    BEACON_URL_FOR_NITRO="http://127.0.0.1:3500"
fi

# --- Build the feed args (mainnet runs primary + delayed backup feed) ---
FEED_ARGS="--node.feed.input.url ${FEED_URL}"
if [ -n "$DELAYED_FEED_URL" ]; then
    FEED_ARGS="$FEED_ARGS --node.feed.input.url ${DELAYED_FEED_URL}"
fi

# --- systemd service: name MUST be "node"; container runs the pinned image ---
# RPC/WS bind to the EC2 internal IP (not 0.0.0.0) and metrics to 127.0.0.1.
# P2P is handled by Nitro's parent-chain connection; no inbound L2 P2P port is
# required for a non-sequencing full node.
cat > /etc/systemd/system/node.service <<EOF
[Unit]
Description=Robinhood Chain Nitro Node (${BC_NETWORK})
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=simple
User=bcuser
Group=bcuser
Restart=always
RestartSec=30
TimeoutStartSec=0
# Nitro flushes its state on SIGTERM; a kill mid-write makes it rewind to the
# last persisted state (hundreds of thousands of blocks). Give it 5 minutes.
TimeoutStopSec=330
EnvironmentFile=/etc/cdk_environment
ExecStartPre=-/usr/bin/docker rm -f robinhood-nitro
ExecStart=/usr/bin/docker run --rm --name robinhood-nitro --network=host \\
  --stop-timeout 300 \\
  --security-opt no-new-privileges:true \\
  -v ${DATA_DIR}:/data \\
  -v ${CONFIG_DIR}:/config:ro \\
  ${NITRO_IMAGE} \\
  --persistent.chain=/data \\
  --persistent.global-config=/data \\
  --chain.info-files=/config/chain-info.json \\
  ${GENESIS_ARG} \\
  ${INIT_URL_ARG} \\
  --parent-chain.connection.url ${ROBINHOOD_L1_RPC_URL} \\
  --parent-chain.blob-client.beacon-url ${BEACON_URL_FOR_NITRO} \\
  --parent-chain.connection.retries 10 \\
  --parent-chain.connection.retry-delay 2s \\
  --parent-chain.connection.retry-errors "429|Too Many Requests|connection reset|EOF|timeout" \\
  --node.inbox-reader.min-blocks-to-read 1 \\
  --node.inbox-reader.default-blocks-to-read 10 \\
  --node.inbox-reader.max-blocks-to-read 20 \\
  --node.inbox-reader.check-delay 2s \\
  ${FEED_ARGS} \\
  --node.staker.enable=false \\
  --execution.forwarding-target ${SEQUENCER_URL} \\
  --http.addr ${EC2_INTERNAL_IP} \\
  --http.port ${RPC_PORT} \\
  --http.vhosts=* \\
  --http.corsdomain=* \\
  --http.api=${HTTP_API} \\
  --http.rpcprefix=/ \\
  --ws.addr ${EC2_INTERNAL_IP} \\
  --ws.port ${WS_PORT} \\
  --ws.api=${WS_API} \\
  --ws.rpcprefix=/ \\
  --metrics \\
  --metrics-server.addr 127.0.0.1 \\
  --metrics-server.port ${METRICS_PORT} \\
  --log-level info
ExecStop=/usr/bin/docker stop --time 300 robinhood-nitro

[Install]
WantedBy=multi-user.target
EOF

# Ubuntu's needrestart restarts every service that uses an upgraded library
# after unattended-upgrades (libc6, dbus...), which restarts the node and costs
# a catch-up. Leave node.service to the operator; the container runs its own
# libraries, so a host library upgrade doesn't affect it.
if [ -d /etc/needrestart ]; then
    mkdir -p /etc/needrestart/conf.d
    cat > /etc/needrestart/conf.d/50-robinhood-node.conf <<'NEEDRESTART_EOF'
# Written by the Robinhood Chain blueprint (user-data/node.sh).
$nrconf{override_rc}{qr(^node\.service$)} = 0;
NEEDRESTART_EOF
fi

systemctl daemon-reload
systemctl enable node.service
systemctl restart node.service

echo "Robinhood Chain node service started"

# Sentinel for the framework/health tooling
touch /data/init-completed
echo "Robinhood Chain node setup completed successfully"
