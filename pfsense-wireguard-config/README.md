# pfSense WireGuard Bulk Provisioning

Provision complete WireGuard site-to-site configurations on pfSense from the command line — tunnel, peer, interface assignment, gateway, static route, and firewall rules — using the [pfSense REST API package](https://pfrest.org/) (pfrest). Built for hub-and-spoke deployments where a single pfSense (e.g., in AWS) terminates tunnels from many remote routers (MikroTik, Netgate, or any WireGuard-capable device).

Born out of a real incident: a pfSense EC2 instance holding ~20 hand-built WireGuard tunnels was deleted, and rebuilding them one at a time through the web UI was not an acceptable answer.

## What each site provision creates

For every row in your CSV, the script replicates the full manual UI workflow:

1. WireGuard tunnel (VPN → WireGuard → Tunnels) with a freshly generated keypair
2. Peer with dynamic endpoint and per-site Allowed IPs (remote initiates)
3. Interface assignment with static IPv4 on the tunnel /30
4. Gateway pointing at the remote side of the /30
5. Gateway attached as the interface's upstream gateway
6. Static route to the remote LAN via that gateway
7. Firewall rules: allow-all on the WG interface, plus a WAN rule for the remote LAN

At the end of a run it prints the pfSense public key and port for every **newly created** tunnel — the only two values you paste into each remote router.

## Idempotency

The bulk script is safe to rerun. Every object is checked before creation:

| Object | Matched by |
|---|---|
| Tunnel | description (`DESCR` column — must be unique) |
| Peer | tunnel + public key |
| Interface | description (`WG_INTERFACE_<SITE>`) |
| Gateway | name (`WG_GW_<SITE>_MK`) |
| Static route | destination network |
| Firewall rules | description + interface |

Existing objects print `[skip]`; missing ones print `[new]` and get created. A run interrupted mid-site resumes exactly where it stopped. Steady-state workflow: append a row to the CSV, rerun, paste the printed pubkey into the new router.

## Scripts

| Script | Purpose |
|---|---|
| `wg-bulk-provision.sh` | CSV-driven, idempotent bulk provisioning (the main tool) |
| `wg-site-provision.sh` | Single-site version with variables at the top (good for a first test) |
| `wg-site-dump.sh` | Read-only: dumps all six objects of an existing site as JSON — use it to validate field names against your installed API version before provisioning |

## Prerequisites

**On the pfSense box** — the REST API package (unofficial, community-maintained; not in the Package Manager). Install via SSH shell, matching your exact pfSense version (`cat /etc/version`):

```sh
# pfSense CE:
pkg-static add https://github.com/pfrest/pfSense-pkg-RESTAPI/releases/latest/download/pfSense-<CE_VERSION>-pkg-RESTAPI.pkg
# pfSense Plus:
pkg-static -C /dev/null add https://github.com/pfrest/pfSense-pkg-RESTAPI/releases/latest/download/pfSense-<PLUS_VERSION>-pkg-RESTAPI.pkg
```

Check the [releases page](https://github.com/pfrest/pfSense-pkg-RESTAPI/releases) for the asset built for your version. Note: pfSense removes unofficial packages during system upgrades — reinstall the package after upgrading.

**On the machine running the scripts** — `curl`, `jq`, and `wireguard-tools` (`brew install wireguard-tools` on macOS, `apt install wireguard-tools` on Debian/Ubuntu). Keys are generated locally with `wg genkey`; private keys are sent once to pfSense over HTTPS and never written to disk.

## Usage

```sh
# 1. Set PF (pfSense URL) and PFUSER in the script header.
#    Password is prompted at runtime (silent, never stored).

# 2. Copy the example and fill in your sites:
cp sites.csv.example sites.csv

# 3. Run:
chmod +x wg-bulk-provision.sh
./wg-bulk-provision.sh sites.csv
```

Authentication uses HTTP Basic auth with a local pfSense account by default. The package also supports API keys (System → REST API → Keys, send as `x-api-key` header) and JWT — swap the curl helper function if you prefer those for long-lived automation.

### CSV format

```
SITE,DESCR,PORT,PEER_DESCR,PEER_PUB,TUN_NET,LOCAL_IP,REMOTE_IP,MTK_LAN,MTK_LAN_MASK
```

Constraints: no commas inside fields; `DESCR` unique per site (it's the tunnel's identity key); `PORT` unique per site; one /30 per site. Maintain the sheet in Excel if you like, but save as plain **CSV (Comma delimited)** — the script also tolerates Excel's UTF-8 BOM and CRLF line endings, but plain CSV avoids both.

### Validating against your API version first (recommended)

Field names can shift slightly between REST API package releases. Build one site by hand in the UI, then:

```sh
./wg-site-dump.sh tun_wg0 WG_INTERFACE_SITE1 WG_GW_SITE1_MK
```

Diff the dumped JSON against the provision payloads. Two findings already baked into these scripts (validated against REST API v2.8.x): the firewall rule `protocol` field must be **omitted** for "any" (there is no `"any"` value), and the tunnel `addresses` field is omitted when the tunnel IP lives on the assigned interface.

## One-time setup on pfSense (not per-site)

- A WAN rule permitting UDP to your WireGuard listen-port range (e.g., 51820–51835)
- HTTPS (webConfigurator) reachable from wherever you run the scripts — in AWS, that means the security group and pfSense WAN rules

## Remote router side

Each remote device needs: the pfSense public key printed by the script, endpoint = pfSense public IP + that site's port, its own tunnel /30 address, and a persistent keepalive (~25s) if it sits behind NAT. The pfSense side treats every peer as a dynamic endpoint, so remote routers initiate.

## Lessons learned / gotchas (see the companion article for war stories)

- macOS: `wg` isn't installed by default; BSD `tr` needs `LC_ALL=C` to strip BOM bytes in a UTF-8 locale (handled in the script)
- Excel "CSV UTF-8" prepends a BOM that silently breaks naive header detection (handled)
- The REST API package must match your exact pfSense version, and disappears on pfSense upgrades
- Back up `config.xml` when you're done. The whole reason this repo exists is a deleted instance with no backup.

## Disclaimer

These scripts modify firewall configuration. Test against a non-production pfSense first. The REST API package is not affiliated with or supported by Netgate. No warranty; review before running.
