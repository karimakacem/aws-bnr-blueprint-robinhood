# Sample AWS Blockchain Node Runner app for Robinhood Chain

| Contributed by |
|:--------------------:|
| [@karimakacem](https://github.com/karimakacem) |

Robinhood Chain is an [Arbitrum](https://arbitrum.io/) chain (Orbit L2) running
[Arbitrum Nitro](https://github.com/OffchainLabs/nitro). This blueprint deploys
a Robinhood Chain full node on AWS, on either **mainnet** (chain ID `4663`,
settling to Ethereum mainnet) or **testnet** (chain ID `46630`, settling to
Ethereum Sepolia).

> This blueprint deploys an RPC full node. It does **not** configure a validator
> (Robinhood Chain validators use BoLD and a permissioned allowlist).

## Overview of Deployment Architectures

### Single Node

A single EC2 instance runs the `offchainlabs/nitro-node` container (host
networking) with an EBS `gp3` data volume mounted at `/data`. RPC/WS/metrics
bind to the instance's internal IP; the node reaches its parent chain through
the L1 execution + beacon endpoints you provide. Good for development and
testing.

### Highly Available (HA) Nodes

Multiple nodes run behind an internal Application Load Balancer in an Auto
Scaling Group. The ALB health-checks each node's RPC port and routes only to
healthy, synced nodes. Suitable for production RPC serving.

## Supported Configurations

| Option | Value |
|---|---|
| Client | Arbitrum Nitro (`offchainlabs/nitro-node:v3.12.4-960ca0a`) |
| Networks | `mainnet` (4663), `testnet` (46630) |
| Deployment modes | `single-node`, `ha-nodes` |
| Default configuration | `nitro-v3.12.4-full.yml` |

## Infrastructure Requirements

| Resource | Recommendation |
|---|---|
| Instance (x86_64) | `r6i.2xlarge` (8 vCPU, 64 GB), Robinhood's documented minimum; `r6i.4xlarge` (128 GB) is their recommendation. The testnet sample uses `m6i.2xlarge` (32 GB). |
| Instance (ARM_64) | `r7g.2xlarge` (8 vCPU, 64 GB) |
| Storage | `gp3`; testnet 1000 GiB, mainnet 2200 GiB (an Offchain Labs restore needs ~2x the snapshot size; the restored mainnet database is about 1,135 GiB) |
| Ports | 8547 (RPC), 8548 (WS), 6070 (metrics) — all VPC-internal |

### Prerequisites

- An Ethereum L1 **execution RPC** endpoint and an L1 **beacon** endpoint for
  the matching network (Ethereum mainnet for `mainnet`, Sepolia for `testnet`).
  Public endpoints are rate-limited; use a paid provider for production.
- The L1 execution RPC must serve `eth_getLogs` for blocks back to the
  snapshot's date: after a restore, Nitro replays the inbox from there.
  publicnode's free RPCs refuse older ranges, so the samples default to
  Tenderly's keyless public gateway.
- Before a fresh node restores anything, `node.sh` checks the L1 RPC: its
  `eth_chainId` must match the parent chain in `chain-info.json`, and it must
  answer `eth_getLogs` for the rollup's Sequencer Inbox about 30 days back. A
  wrong-network or pruned endpoint stops setup within a minute, with the
  endpoint's own error, instead of failing hours later after the restore.
  Snapshots older than 30 days need history further back than the check
  covers.
- **Testnet only:** the node starts a local *blob proxy* in front of the
  Sepolia beacon. It asks the beacon first and falls back to Blockscout, which
  keeps some, but not all, pruned blob data. Mainnet talks to its
  Ethereum-mainnet beacon directly and runs no proxy.

> **Tip:** run the deployment commands from AWS CloudShell, which already has
> AWS credentials and the required tooling.

## Setup Instructions

> For general setup (clone, install, bootstrap), follow the Node Runners
> [Getting Started](https://aws-samples.github.io/aws-blockchain-node-runners/docs/getting-started/quickstart)
> guide, then install this blueprint:
>
> ```bash
> npm install github:karimakacem/aws-bnr-blueprint-robinhood --legacy-peer-deps
> ```

### Step 1: Configure Environment

```bash
cp node_modules/aws-bnr-blueprint-robinhood/samples/.env-testnet-nitro-full .env
# Edit AWS_ACCOUNT_ID, AWS_REGION, and the ROBINHOOD_L1_* endpoints
```

### Step 2: Choose Configuration

| Sample | Network | Mode |
|---|---|---|
| `.env-testnet-nitro-full` | testnet | single-node |
| `.env-mainnet-nitro-full` | mainnet | single-node |
| `.env-mainnet-nitro-full-ha` | mainnet | ha-nodes |

### Step 3: Deploy

```bash
npx cdk deploy --json --outputs-file deploy-output.json
```

> **AI Alternative:** you can also deploy with the `@deploy` AI prompt, which
> reads your `.env` and runs the deployment workflow for you.

### Step 4: Monitor Deployment

```bash
export INSTANCE_ID=$(jq -r '..|.InstanceId? | select(. != null)' deploy-output.json)
aws ssm start-session --target "$INSTANCE_ID" --region "$AWS_REGION"
sudo systemctl status node
sudo journalctl -u node -f
```

### Step 5: Verify Node Operation

```bash
# From the instance (RPC binds to the internal IP):
IP=$(curl -s http://169.254.169.254/latest/meta-data/local-ipv4)
curl -s -X POST -H "Content-Type: application/json" \
  --data '{"jsonrpc":"2.0","method":"eth_syncing","params":[],"id":1}' \
  "http://$IP:8547"
# A fully synced node returns {"result":false}.
```

## Configuration Options

| Variable | Description | Default |
|---|---|---|
| `BC_NETWORK` | `mainnet` or `testnet` | — |
| `ROBINHOOD_L1_RPC_URL` | Ethereum L1 execution RPC (required) | — |
| `ROBINHOOD_L1_BEACON_URL` | Ethereum L1 beacon API (required) | — |
| `ROBINHOOD_SNAPSHOT_URL` | Offchain Labs snapshot directory URL (see [Database Snapshots](#database-snapshots)) | unset |
| `SNAPSHOT_ENABLED`, `SNAPSHOT_PROVIDER` | `"true"` and `"blockchain-snapshots"` to restore from Blockchain Snapshots on AWS (mainnet) | `"false"`, unset |

The ports are fixed: 8547 (JSON-RPC), 8548 (WebSocket) and 6070 (metrics,
bound to `127.0.0.1`). The security group and the HA health check take them
from `package.json`.

On `mainnet` the node subscribes to both the primary feed and the delayed
backup feed (`wss://feed.mainnet…` + `wss://delayed-feed.mainnet…`) for
resilience; on `testnet` it uses the single testnet feed.

## Database Snapshots

A fresh node restores a pruned Nitro database snapshot on first start instead
of syncing from genesis, which also avoids the need for an archive-grade L1
endpoint. There are two sources.

### Blockchain Snapshots on AWS (mainnet)

[Blockchain Snapshots on AWS](https://awslabs.github.io/blockchain-snapshots/)
publishes the latest Robinhood Chain mainnet snapshot (`robinhood-mainnet-nitro`)
in S3 in `us-east-1`, `us-east-2`, `eu-west-1` and `ap-northeast-1`. The node
restores it from the same Region before Nitro starts:

```bash
SNAPSHOT_ENABLED="true"
SNAPSHOT_PROVIDER="blockchain-snapshots"
```

- **Needs a Node Runners checkout from 4 December 2026 or later**
  ([aws-blockchain-node-runners#416](https://github.com/aws-samples/aws-blockchain-node-runners/pull/416)).
  The framework grants the instance read access to the snapshot bucket and
  runs the restore. With an older checkout, `node.sh` stops with an error
  instead of syncing from genesis.
- **Needs an S3 gateway VPC endpoint** in the VPC, associated with the route
  table of the node's subnet (HA: every public subnet). The stack doesn't
  create or check it: without one, the restore stops at boot with
  `cannot reach s3://blockchain-snapshots-<region>`. The Node Runners
  [Blockchain Snapshots guide](https://aws-samples.github.io/aws-blockchain-node-runners/docs/guides/blockchain-snapshots)
  has the commands to create the endpoint.
- **Needs the extracted size free.** In November 2026 the snapshot was a
  781 GB download that extracted to 1.22 TB (about 1,135 GiB), so keep the
  sample's 2200 GiB volume for growth. In our test in `us-east-1` on an
  `r6i.2xlarge` with the sample's `gp3` volume, the restore took 39 minutes,
  limited by the volume's 500 MB/s throughput. Raise `DATA_VOL_1_THROUGHPUT`
  (and use a larger instance for its network bandwidth) to shorten it.
- The snapshot is the newest in the catalog at boot. It is not
  signature-verified; Nitro validates the chain from there as usual.
- Testnet has no snapshot in the catalog, and synthesis rejects the option for
  `BC_NETWORK="testnet"`.

`ROBINHOOD_SNAPSHOT_URL` is ignored when this option is on.

### Offchain Labs snapshots

Offchain Labs publishes snapshots for both networks. Find the latest at
[snapshot-explorer.arbitrum.io](https://snapshot-explorer.arbitrum.io/?chain=Robinhood+Chain)
(mainnet) or
[Robinhood Chain Sepolia](https://snapshot-explorer.arbitrum.io/?chain=Robinhood+Chain+Sepolia)
(testnet), and set `ROBINHOOD_SNAPSHOT_URL` in your `.env`.

- **Use the snapshot directory URL with a trailing slash**, for example
  `https://robinhood-snapshots.offchainlabs.com/robinhood%20chain/2026-10-09-3d32b936/`.
  Nitro reads the directory's `.manifest.txt`, downloads every part, verifies
  each checksum, then joins and extracts them
  ([Nitro database snapshots](https://docs.arbitrum.io/run-arbitrum-node/nitro/nitro-database-snapshots)).
  Do not point it at a `pruned.tar.partNNNN` file: mainnet snapshots are split
  into ~500 GB parts, and a single part passes its own checksum but fails
  extraction with `unexpected EOF`. `node.sh` rewrites a part URL to its
  directory for you.
- **Size the data volume for ~2x the snapshot.** The restore holds the parts
  and the joined archive at the same time. The 2026-10-09 mainnet snapshot is
  925 GiB, so the mainnet samples use `DATA_VOL_1_SIZE="2200"`; testnet
  snapshots are ~250 GiB and fit the default 1000 GiB.
- Keep `SNAPSHOT_ENABLED="false"` for this option.
- During the download, Nitro logs its progress as one long line that grows
  with every update. Nitro has no flag to change this; the line stops once the
  download finishes. Blockchain Snapshots on AWS avoids it.

## Troubleshooting

Primary diagnostics are in CloudWatch Logs and `journalctl`.

- **Node not starting:** `sudo journalctl -u node -n 200`. Check the L1
  endpoints are reachable and not placeholders.
- **Testnet blob errors / stuck sync:** check the proxy —
  `sudo journalctl -u blob-proxy -n 100`.
- **Sync panels empty:** `user-data/syncchecker.sh` reports `c1_block_height`
  and `c1_blocks_behind` to the `CWAgent` namespace every minute. Check
  `sudo journalctl -u syncchecker -n 20`. While a snapshot restores, the
  height is 0 and the gap is the whole chain.
- **Blockchain Snapshots restore failed:** look for `[blockchain-snapshots]`
  in the `cloud-init-output` log group. `cannot reach s3://blockchain-snapshots-<region>`
  means the S3 gateway endpoint is missing from the subnet's route table. Fix
  it and reboot the instance to retry. See also the Node Runners
  [troubleshooting guide](https://aws-samples.github.io/aws-blockchain-node-runners/docs/guides/troubleshooting#blockchain-snapshots-on-aws-restore-failed).
- **`SHA-256 mismatch` for a chain file:** Robinhood republished
  `chain-info.json` or `genesis.json`. Check what changed against Robinhood's
  docs, then update the hash in the configuration file.
- **Health check failures (HA):** the ALB checks RPC port 8547 and accepts
  `200,400` (Nitro answers a plain `GET /` with 400). The port only opens once
  the snapshot is restored, and a mainnet restore takes far longer than the
  health-check grace period (`HA_ALB_HEALTHCHECK_GRACE_PERIOD_MIN`, at most 300
  minutes; a restore took about 10 hours in testing). Suspend replacement
  right after deploy so the ASG does not replace nodes that are still
  restoring, then resume it once they serve:

  ```bash
  aws autoscaling suspend-processes --auto-scaling-group-name <asg> --scaling-processes ReplaceUnhealthy
  # ...after every node answers on 8547 and the ALB shows every target healthy.
  # A node the ASG marked Unhealthy during the restore keeps that flag even
  # after it starts serving; clear it first, or resuming terminates it:
  aws autoscaling set-instance-health --instance-id <id> --health-status Healthy
  aws autoscaling resume-processes --auto-scaling-group-name <asg> --scaling-processes ReplaceUnhealthy
  ```

See the Node Runners [Troubleshooting Guide](https://aws-samples.github.io/aws-blockchain-node-runners/docs/guides/troubleshooting) for more.

## Upgrades

- **Upgrade the Nitro client:** run `scripts/bump.sh` (see
  [Maintenance](#maintenance)), then redeploy.
- **Rolling updates (HA):** replace instances one at a time through the Auto
  Scaling Group so RPC capacity is preserved.
- **Host OS updates:** Ubuntu's unattended-upgrades still installs security
  updates, but `needrestart` is told to leave `node.service` alone, because
  the container ships its own libraries. A kernel update needs a reboot you
  schedule yourself.
- **Stopping the node:** `systemctl stop node` gives Nitro up to 5 minutes to
  write its state to disk. Killing it sooner makes it roll back to the last
  saved state on the next start, which can mean hundreds of thousands of
  blocks to replay.

## Cost Optimization

- **Storage:** testnet fits in 1000 GiB `gp3`. Mainnet needs 2200 GiB for
  an Offchain Labs restore. The restored database is about 1,135 GiB, so with
  Blockchain Snapshots on AWS the extra space is headroom for growth.
- **Compute:** use the ARM_64 option (`r7g.2xlarge`) for a lower price/perf
  point; right-size after observing real load.
- **Network:** keep the ALB internal unless you must expose RPC publicly.

## Security Considerations

- RPC, WS, and metrics bind to the instance's internal IP (never `0.0.0.0`); the
  blob proxy binds to `127.0.0.1`.
- systemd starts the container as `bcuser` (UID/GID 1002). `bcuser` is in the
  `docker` group, which is root-equivalent on the host. Inside the container,
  Nitro runs as the image's own non-root user with `no-new-privileges`, on
  host networking.
- The chain data directory (`/data/nitro`) is owned by the image's user with
  mode `750`. The chain files are mounted read-only and checked against
  SHA-256 hashes pinned in the configuration file.
- The testnet blob proxy runs as `bcuser` with `NoNewPrivileges`,
  `ProtectSystem=strict` and `ProtectHome`, and serves only `/eth/` beacon
  API paths.
- The default ALB is internal and restricted to the VPC CIDR; exposing it to the
  internet requires explicitly setting `HA_ALB_INTERNET_FACING` **and**
  `HA_ALB_ALLOWED_CIDR`.
- The Nitro image is pinned to an immutable tag; `node.sh` refuses `latest`.

## FAQ

**Can I run a validator?** No — this blueprint deploys an RPC full node.
Robinhood Chain validators use BoLD and a permissioned allowlist.

**Do I need an archive beacon node for testnet?** Not if the snapshot is
recent. Beacons keep blobs for about 18 days, and the node only needs blobs
from the snapshot's date onward. For older blobs the proxy falls back to
Blockscout, which does not have every blob's data.

**Does mainnet need the blob proxy?** No. It is testnet-only and `node.sh`
starts it only when `BC_NETWORK=testnet`.

## Additional Resources

- [Robinhood Chain — Run a full node](https://docs.robinhood.com/chain/run-a-full-node)
- [Robinhood Chain docs](https://docs.robinhood.com/chain)
- [Arbitrum Nitro](https://github.com/OffchainLabs/nitro)

## Support

Open an issue in [this repository](https://github.com/karimakacem/aws-bnr-blueprint-robinhood/issues).
For framework issues, use [aws-blockchain-node-runners](https://github.com/aws-samples/aws-blockchain-node-runners).

## Maintenance

The client image is pinned to a fixed release. A weekly `release-watch`
workflow compares it with the latest upstream release and opens an issue when
the pin falls behind. To move to a new release:

```bash
scripts/bump.sh --show                                  # current pins
scripts/bump.sh <new-config-file> <image>=<new-tag>     # rename + repin
scripts/validate.sh                                     # tests + cdk synth
```

`scripts/validate.sh` installs this blueprint into a clean Node Runners
checkout, runs the integration tests, and synthesizes every sample. CI runs it
on every push and weekly against Node Runners `main`.
