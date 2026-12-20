// Copyright 2026 Karim Akacem
// SPDX-License-Identifier: Apache-2.0
//
// Runs inside an aws-blockchain-node-runners checkout with this blueprint
// installed (see .github/workflows/ci.yml): copy this file to test/integration/.

import * as fs from 'fs';
import * as path from 'path';
import { ConfigurationLoader } from '../../lib/core/configuration-loader';
import { DeploymentMode } from '../../lib/interfaces/enums';

const BLUEPRINT = path.join(process.cwd(), 'node_modules', 'aws-bnr-blueprint-robinhood');
const CONFIG = 'nitro-v3.13.0-full.yml';
const SAMPLES: Array<{ file: string; network: string; mode: DeploymentMode; minDataGiB: number }> = [
    { file: '.env-testnet-nitro-full', network: 'testnet', mode: DeploymentMode.SINGLE_NODE, minDataGiB: 1000 },
    // A mainnet restore holds the snapshot parts and the joined archive at once
    // (~2x the ~925 GiB snapshot), so mainnet needs the larger volume.
    { file: '.env-mainnet-nitro-full', network: 'mainnet', mode: DeploymentMode.SINGLE_NODE, minDataGiB: 2200 },
    { file: '.env-mainnet-nitro-full-ha', network: 'mainnet', mode: DeploymentMode.HA_NODES, minDataGiB: 2200 },
];

describe('Robinhood Chain Protocol Configuration', () => {
    let configLoader: ConfigurationLoader;

    beforeEach(() => {
        configLoader = new ConfigurationLoader('blueprints');
    });

    describe('Protocol Configuration', () => {
        it('should load the Robinhood protocol configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('robinhood');

            expect(protocolConfig.BLOCKCHAIN_PROTOCOL).toBe('robinhood');
            expect(protocolConfig.supportedDeploymentModes).toContain(DeploymentMode.SINGLE_NODE);
            expect(protocolConfig.supportedDeploymentModes).toContain(DeploymentMode.HA_NODES);
            expect(protocolConfig.BC_NETWORKS).toEqual(['mainnet', 'testnet']);
        });

        it('should default to the pinned client configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('robinhood');

            expect(protocolConfig.defaultConfiguration).toBe(CONFIG);
            expect(protocolConfig.availableConfigurations.map(c => c.name)).toContain(CONFIG);
        });

        it('should expose only VPC-internal RPC, WebSocket and metrics ports', () => {
            const protocolConfig = configLoader.loadProtocolConfig('robinhood');

            expect(protocolConfig.requiredPorts.map(p => p.port).sort()).toEqual([6070, 8547, 8548]);
            protocolConfig.requiredPorts.forEach(p => {
                expect(p.protocol).toBe('tcp');
                expect(p.public).toBe(false);
            });
        });

        it('should declare the L1 endpoints as ROBINHOOD custom variables', () => {
            const protocolConfig = configLoader.loadProtocolConfig('robinhood');

            expect(protocolConfig.customEnvVarsNamePrefix).toBe('ROBINHOOD');
            const names = (protocolConfig.customEnvVars ?? []).map(v => v.split('=')[0]);
            expect(names).toContain('ROBINHOOD_L1_RPC_URL');
            expect(names).toContain('ROBINHOOD_L1_BEACON_URL');
        });
    });

    describe.each(SAMPLES)('Sample $file', ({ file, network, mode, minDataGiB }) => {
        const envPath = path.join(BLUEPRINT, 'samples', file);

        it('should load with the expected network, mode and client configuration', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(envConfig.BLOCKCHAIN_PROTOCOL).toBe('robinhood');
            expect(envConfig.BC_NETWORK).toBe(network);
            expect(envConfig.DEPLOYMENT_MODE).toBe(mode);
            expect(envConfig.CLIENT_CONFIG).toBe(CONFIG);
        });

        it('should pass configuration validation apart from the account ID placeholder', () => {
            // Samples ship the repo-wide AWS_ACCOUNT_ID placeholder; users set
            // their own. Every other validation rule must pass. (The stand-in ID
            // is built at runtime so git-secrets does not flag a literal.)
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const result = configLoader.validateConfiguration({ ...envConfig, AWS_ACCOUNT_ID: '1'.repeat(12) });

            expect(result.errors).toEqual([]);
            expect(result.isValid).toBe(true);
        });

        it('should set real L1 endpoints for its parent chain', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const rpc = envConfig.CUSTOM_VARIABLES.ROBINHOOD_L1_RPC_URL;
            const beacon = envConfig.CUSTOM_VARIABLES.ROBINHOOD_L1_BEACON_URL;

            expect(rpc).toMatch(/^https:\/\//);
            expect(beacon).toMatch(/^https:\/\//);
            expect(rpc).not.toContain('your-');
            expect(beacon).not.toContain('your-');
            // publicnode's free execution RPC refuses the historical eth_getLogs
            // Nitro needs after a snapshot restore.
            expect(rpc).not.toContain('publicnode');
            if (network === 'testnet') {
                expect(rpc).toContain('sepolia');
                expect(beacon).toContain('sepolia');
            } else {
                expect(rpc).not.toContain('sepolia');
                expect(beacon).not.toContain('sepolia');
            }
        });

        it('should size the data volume for the snapshot restore', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const dataVol = envConfig.DATA_VOLUMES.find(v => v.MOUNT_PATH === '/data');

            expect(dataVol).toBeDefined();
            expect(dataVol!.SIZE).toBeGreaterThanOrEqual(minDataGiB);
        });

        it('should leave the framework S3 snapshot restore disabled', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(envConfig.SNAPSHOT_ENABLED).toBe(false);
        });
    });

    describe('HA sample', () => {
        it('should accept the HTTP 400 Nitro returns for a plain GET on the RPC port', () => {
            const envPath = path.join(BLUEPRINT, 'samples', '.env-mainnet-nitro-full-ha');
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(configLoader.validateHAConfigVariables(envConfig).isValid).toBe(true);
            expect(envConfig.HA_CONFIG!.HA_ALB_HEALTHCHECK_PORT).toBe(8547);
            expect(envConfig.HA_CONFIG!.HA_ALB_HEALTHCHECK_HTTP_CODES.split(',')).toContain('400');
        });
    });

    describe('Blockchain Snapshots on AWS', () => {
        const pkg = JSON.parse(fs.readFileSync(path.join(BLUEPRINT, 'package.json'), 'utf8'))['aws-blockchain-node-runner'];

        it('should map only mainnet to the Robinhood catalog snapshot', () => {
            const config = pkg.availableConfigurations.find((c: { name: string }) => c.name === CONFIG);

            // Testnet has no snapshot in the catalog.
            expect(config.blockchainSnapshots).toEqual({ mainnet: 'robinhood-mainnet-nitro' });
        });

        it('should restore into the Nitro database directory and refuse to run without the framework helper', () => {
            const nodeSh = fs.readFileSync(path.join(BLUEPRINT, 'user-data', 'node.sh'), 'utf8');

            expect(nodeSh).toContain('SNAPSHOT_PROVIDER:-}" = "blockchain-snapshots"');
            expect(nodeSh).toMatch(/if \[ ! -f "\$SNAPSHOT_HELPER" \]; then[\s\S]*?exit 1/);
            expect(nodeSh).toContain('bash "$SNAPSHOT_HELPER" "$DB_DIR"');
            expect(nodeSh).toContain('DB_DIR="$DATA_DIR/nitro"');
            // Nitro's own download must not also run.
            expect(nodeSh).toContain('if [ -z "$USE_BLOCKCHAIN_SNAPSHOTS" ] && [ -n "${ROBINHOOD_SNAPSHOT_URL:-}" ]');
        });

        it.each(['.env-mainnet-nitro-full', '.env-mainnet-nitro-full-ha'])('should document the option in %s', file => {
            const sample = fs.readFileSync(path.join(BLUEPRINT, 'samples', file), 'utf8');

            expect(sample).toMatch(/^# SNAPSHOT_PROVIDER="blockchain-snapshots"$/m);
        });
    });

    describe('Hardening', () => {
        const nodeSh = fs.readFileSync(path.join(BLUEPRINT, 'user-data', 'node.sh'), 'utf8');

        it('should not make anything world-writable', () => {
            expect(nodeSh).not.toMatch(/chmod\s+(-R\s+)?[0-7]?[0-7][0-7][2367]\b/);
            expect(nodeSh).not.toMatch(/chmod\s+(-R\s+)?\S*o\+w/);
        });

        it('should give the data directory to the image user and run the container without new privileges', () => {
            expect(nodeSh).toContain('--entrypoint id "${NITRO_IMAGE}" -u');
            expect(nodeSh).toContain('chown -R "${NITRO_UID}:${NITRO_GID}" "$DATA_DIR"');
            expect(nodeSh).toContain('chmod 0750 "$DATA_DIR"');
            expect(nodeSh).toContain('--security-opt no-new-privileges:true');
            expect(nodeSh).toContain('-v ${CONFIG_DIR}:/config:ro');
        });

        it('should run the blob proxy unprivileged and sandboxed', () => {
            const unit = nodeSh.match(/blob-proxy\.service <<'PROXY_EOF'\n([\s\S]*?)\nPROXY_EOF/)![1];

            ['User=bcuser', 'NoNewPrivileges=yes', 'ProtectSystem=strict', 'ProtectHome=yes', 'PrivateTmp=yes'].forEach(line => {
                expect(unit).toMatch(new RegExp(`^${line}$`, 'm'));
            });
            expect(nodeSh).toContain('systemctl restart blob-proxy.service');
        });

        it('should pin a SHA-256 for every chain file it downloads', () => {
            const marker = fs.readFileSync(path.join(BLUEPRINT, 'configurations', CONFIG), 'utf8');
            const urlKeys = [...marker.matchAll(/^((?:mainnet|testnet)_(?:chain_info|genesis))_url:/gm)].map(m => m[1]);

            expect(urlKeys.sort()).toEqual(['mainnet_chain_info', 'mainnet_genesis', 'testnet_chain_info']);
            urlKeys.forEach(key => {
                expect(marker).toMatch(new RegExp(`^${key}_sha256: "[0-9a-f]{64}"$`, 'm'));
            });
            expect(nodeSh).toContain('download_verified "$CHAIN_INFO_URL" "$CHAIN_INFO_SHA256"');
            expect(nodeSh).toContain('download_verified "$GENESIS_URL" "$GENESIS_SHA256"');
        });

        it('should check the L1 RPC chain and history before any snapshot restore', () => {
            const preflight = nodeSh.indexOf('l1_preflight true');

            expect(preflight).toBeGreaterThan(0);
            expect(preflight).toBeLessThan(nodeSh.indexOf('bash "$SNAPSHOT_HELPER"'));
            expect(preflight).toBeLessThan(nodeSh.indexOf('INIT_URL_ARG="--init.url='));
            // Expected chain comes from the verified chain-info.json, not a literal.
            expect(nodeSh).toContain('want_chain = int(info["parent-chain-id"])');
            expect(nodeSh).toContain('"eth_getLogs", [{"address": inbox');
        });

        it('should give Nitro time to shut down cleanly and keep needrestart away from it', () => {
            expect(nodeSh).toContain('--stop-timeout 300');
            expect(nodeSh).toContain('ExecStop=/usr/bin/docker stop --time 300 robinhood-nitro');
            expect(nodeSh).toMatch(/^TimeoutStopSec=(\d+)$/m);
            expect(Number(nodeSh.match(/^TimeoutStopSec=(\d+)$/m)![1])).toBeGreaterThan(300);
            expect(nodeSh).toContain('$nrconf{override_rc}{qr(^node\\.service$)} = 0;');
        });

        it('should keep fixed ports instead of overrides the security group ignores', () => {
            const files = ['user-data/node.sh', 'README.md', ...fs.readdirSync(path.join(BLUEPRINT, 'samples')).map(f => `samples/${f}`)];
            files.forEach(f => {
                expect(fs.readFileSync(path.join(BLUEPRINT, f), 'utf8')).not.toMatch(/ROBINHOOD_(RPC|WS|METRICS)_PORT/);
            });
        });
    });

    describe('Sizing', () => {
        const pkg = JSON.parse(fs.readFileSync(path.join(BLUEPRINT, 'package.json'), 'utf8'))['aws-blockchain-node-runner'];
        // 8 vCPU / 64 GB or larger, Robinhood's documented minimum.
        const MEMORY_OPTIMIZED = /^r\d+[a-z]*\.(2|4|8|12|16)xlarge$/;

        it('should default to 64 GB instance types', () => {
            expect(pkg.defaultInstanceTypes.x86_64).toMatch(MEMORY_OPTIMIZED);
            expect(pkg.defaultInstanceTypes.ARM_64).toMatch(MEMORY_OPTIMIZED);
        });

        it.each(['.env-mainnet-nitro-full', '.env-mainnet-nitro-full-ha'])('should use a 64 GB instance in %s', file => {
            const envConfig = configLoader.loadEnvironmentConfig(path.join(BLUEPRINT, 'samples', file));

            expect(envConfig.INSTANCE_TYPE).toMatch(MEMORY_OPTIMIZED);
        });
    });

    describe('Sync checker', () => {
        const checker = path.join(BLUEPRINT, 'user-data', 'syncchecker.sh');

        it('should report c1 metrics to the CWAgent namespace', () => {
            const src = fs.readFileSync(checker, 'utf8');

            expect(src).toContain('--namespace "CWAgent"');
            expect(src).toContain('put_metric c1_block_height');
            expect(src).toContain('put_metric c1_blocks_behind');
            // The chain tip is the same sequencer node.sh forwards to.
            expect(src).toContain('cfg mainnet_sequencer_url');
            expect(src).toContain('cfg testnet_sequencer_url');
        });
    });

    describe('Authorship', () => {
        it('should not carry an Amazon copyright header in any shipped or test file', () => {
            const walk = (dir: string): string[] => fs.readdirSync(dir, { withFileTypes: true }).flatMap(e =>
                e.isDirectory() ? walk(path.join(dir, e.name)) : [path.join(dir, e.name)]);
            const files = ['configurations', 'samples', 'user-data'].flatMap(d => walk(path.join(BLUEPRINT, d)));

            files.push(__filename);
            // Built at runtime so this file does not match its own pattern.
            const amazonHeader = new RegExp(['Copyright', 'Amazon'].join(' '));
            files.forEach(f => {
                expect(fs.readFileSync(f, 'utf8')).not.toMatch(amazonHeader);
            });
        });
    });

    describe('Blueprint files', () => {
        it('should ship the required files', () => {
            ['package.json', 'README.md', 'user-data/node.sh', 'user-data/syncchecker.sh', 'user-data/common/blob-proxy.py'].forEach(f => {
                expect(fs.existsSync(path.join(BLUEPRINT, f))).toBe(true);
            });
        });

        it('should have a file for every available configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('robinhood');

            protocolConfig.availableConfigurations.forEach(config => {
                expect(fs.existsSync(path.join(BLUEPRINT, 'configurations', config.name))).toBe(true);
            });
        });

        it('should pin the Nitro image to the configuration version with an immutable tag', () => {
            const version = CONFIG.match(/^nitro-(v\d+\.\d+\.\d+)-full\.yml$/)![1];
            const marker = fs.readFileSync(path.join(BLUEPRINT, 'configurations', CONFIG), 'utf8');

            expect(marker).toMatch(new RegExp(`^nitro_image: "offchainlabs/nitro-node:${version.replace(/\./g, '\\.')}-[0-9a-f]{7}"$`, 'm'));
            expect(marker).not.toMatch(/nitro-node:latest\b/);
        });
    });
});
