# Rebuilding 20 WireGuard Tunnels on pfSense — From the CLI, Not the UI

*How a deleted EC2 instance turned into a fully scripted, idempotent, CSV-driven WireGuard provisioning pipeline using the pfSense REST API.*

---

## The incident

I run a hub-and-spoke WireGuard deployment: a pfSense instance in AWS terminates site-to-site tunnels from roughly twenty remote MikroTik routers, giving each remote site access to the VPC and giving the hub reachability into each remote LAN. Every one of those tunnels had been built by hand in the pfSense web UI — tunnel, peer, interface assignment, gateway, static route, firewall rules. Six configuration objects per site, times twenty sites.

Then the EC2 instance was deleted. No config backup.

I knew exactly how to rebuild everything in the UI. I also knew I never wanted to click through that workflow twenty times — and that if this ever happened again, I wanted the rebuild to be one command. This is the walkthrough of how I scripted it, including every gotcha I hit along the way. All scripts live in the companion GitHub repo.

## The problem with "pfSense CLI"

pfSense doesn't have a first-class CLI for configuration. The web UI is PHP that writes to `/cf/conf/config.xml`; there's no `pfctl`-style command that creates a WireGuard tunnel or a gateway. The realistic options:

1. **Edit `config.xml` directly** — fragile, easy to corrupt, and you still have to trigger the right reload functions.
2. **`pfSsh.php` (the PHP developer shell)** — scriptable, but undocumented and version-sensitive.
3. **The pfSense REST API package** ([pfrest.org](https://pfrest.org/)) — an unofficial, community-maintained package that exposes 200+ REST endpoints covering everything the UI does, including the WireGuard package, interfaces, routing, and firewall rules. There's also an Ansible collection built on top of it.
4. **Restore a config backup** — the correct answer, if you have one. I didn't. (Spoiler: I do now.)

Option 3 wins for this job: every step of my UI workflow has a curl-able equivalent, responses are JSON, and the package ships interactive Swagger docs on the firewall itself.

## Installing the REST API package

This package is **not** in the pfSense Package Manager (that only lists Netgate's official repo). It installs from the shell, and the build must match your exact pfSense version:

```sh
# SSH in, option 8 for shell, then:
cat /etc/version        # e.g. 26.03.1-RELEASE

# pfSense Plus:
pkg-static -C /dev/null add https://github.com/pfrest/pfSense-pkg-RESTAPI/releases/latest/download/pfSense-26.03.1-pkg-RESTAPI.pkg

# pfSense CE uses the same URL pattern with the CE version string, e.g. pfSense-2.8.1-pkg-RESTAPI.pkg
```

Gotcha #1: I initially requested a package for the wrong version and got `Failed to fetch`. The filename version must match `/etc/version` exactly — check the project's releases page for the asset built for your release. On newer pfSense Plus you may also see a `database version is newer than libpkg` warning; it's cosmetic.

After install (no reboot needed), a **System → REST API** menu appears in the GUI, and the Swagger documentation for your exact installed version lives under System → REST API → Documentation. Smoke test:

```sh
curl -k -u admin https://<pfsense-ip>/api/v2/status/system
```

JSON with `"code": 200` means you're in business. HTML starting with `<!DOCTYPE` means the package isn't installed on the box you're talking to.

Authentication supports local users (Basic auth), API keys, and JWT. For a one-off rebuild run from my laptop, Basic auth with a runtime password prompt was the right tradeoff — the scripts prompt silently (`stty -echo`) and never write the password to disk or shell history. For long-lived automation, generate an API key instead.

One operational note for your runbook: pfSense **removes unofficial packages during system upgrades**. Reinstall the package after upgrading; your config and keys survive, only the package binary needs re-adding.

## Mapping the UI workflow to API calls

Here is the manual UI workflow for one site, and its API equivalent. Base pattern for every call:

```sh
C() { curl -sk -u "admin:$PASS" -H "Content-Type: application/json" "$@"; }
PF="https://<pfsense-ip>"
```

**1. VPN → WireGuard → Tunnels → Add** becomes:

```sh
TUN=$(C -X POST "$PF/api/v2/vpn/wireguard/tunnel" -d '{
  "enabled": true,
  "descr": "Site 1 Office MikroTik",
  "listenport": "51820",
  "privatekey": "<wg genkey output>"
}' | jq -r '.data.name')     # returns tun_wg0, tun_wg1, ...
```

Each tunnel gets its own keypair, generated locally with `wg genkey`. The corresponding public key is the only secret-adjacent thing the remote router needs.

**2. VPN → WireGuard → Peers → Add** becomes:

```sh
C -X POST "$PF/api/v2/vpn/wireguard/peer" -d "{
  \"enabled\": true,
  \"tun\": \"$TUN\",
  \"descr\": \"Site 1 MikroTik\",
  \"publickey\": \"<remote router pubkey>\",
  \"allowedips\": [
    {\"address\": \"172.31.0.0\",   \"mask\": 16, \"descr\": \"AWS Network\"},
    {\"address\": \"192.168.88.0\", \"mask\": 24, \"descr\": \"Remote LAN\"},
    {\"address\": \"10.99.99.0\",   \"mask\": 30, \"descr\": \"Tunnel Network\"}
  ]
}"
```

In my topology the remote routers initiate (they're behind NAT; the hub has the public IP), so the pfSense-side peer is a *dynamic endpoint*: no `endpoint`, no `port`, no keepalive on the hub side.

**3. Apply** — the UI's Apply button is its own endpoint, and this matters:

```sh
C -X POST "$PF/api/v2/vpn/wireguard/apply"
```

The apply is what actually creates the `tun_wgX` device in the OS. The next step depends on that device existing, so the script polls the tunnel list until it appears before proceeding — the API equivalent of the UI quietly refusing to enable an interface for a tunnel that isn't there yet.

**4. Interfaces → Assignments** becomes:

```sh
IFID=$(C -X POST "$PF/api/v2/interface" -d "{
  \"if\": \"$TUN\",
  \"descr\": \"WG_INTERFACE_SITE1\",
  \"enable\": true,
  \"typev4\": \"static\",
  \"ipaddr\": \"10.99.99.1\",
  \"subnet\": 30,
  \"typev6\": \"none\"
}" | jq -r '.data.id')       # returns the internal name: opt1, opt2, ...
C -X POST "$PF/api/v2/interface/apply"
```

The tunnel /30 lives on the assigned interface (not in the tunnel's own `addresses` field) — that's what enables the next two steps.

**5. System → Routing → Gateways → Add**, pointing at the remote side of the /30:

```sh
C -X POST "$PF/api/v2/routing/gateway" -d "{
  \"name\": \"WG_GW_SITE1_MK\",
  \"interface\": \"$IFID\",
  \"ipprotocol\": \"inet\",
  \"gateway\": \"10.99.99.2\",
  \"descr\": \"Site 1 Office MikroTik\"
}"
```

Sequencing note the UI hides from you: the interface must exist **before** the gateway (a gateway attaches to an interface), and since my interfaces have an upstream gateway selected, the order is interface → gateway → PATCH the interface to attach it:

```sh
C -X PATCH "$PF/api/v2/interface" -d "{\"id\": \"$IFID\", \"gateway\": \"WG_GW_SITE1_MK\"}"
C -X POST "$PF/api/v2/interface/apply"
```

**6. System → Routing → Static Routes** and **Firewall → Rules** round it out:

```sh
C -X POST "$PF/api/v2/routing/static_route" -d '{
  "network": "192.168.88.0/24",
  "gateway": "WG_GW_SITE1_MK",
  "descr": "Route to Site 1"
}'
C -X POST "$PF/api/v2/routing/apply"

C -X POST "$PF/api/v2/firewall/rule" -d "{
  \"type\": \"pass\",
  \"interface\": [\"$IFID\"],
  \"ipprotocol\": \"inet\",
  \"source\": \"$IFID\",
  \"destination\": \"any\",
  \"descr\": \"Default allow SITE1 WG to any\"
}"
C -X POST "$PF/api/v2/firewall/apply"
```

Two rules are one-time rather than per-site in my setup: a WAN rule allowing UDP to the whole listen-port range (51820–51835 covers all sites), and any hub-wide allows.

## Trust, but verify: dump your hand-built config first

Field names in the REST API can differ subtly between package versions, and I did not want to discover a mismatch on site 14 of 20. So before writing anything, I built **one** site by hand in the UI, then wrote a read-only dump script that GETs all six objects and saves them as JSON:

```sh
./wg-site-dump.sh tun_wg0 WG_INTERFACE_SITE1 WG_GW_SITE1_MK
```

Diffing that JSON against my planned POST payloads caught two real bugs before they ever hit the API:

- **`protocol: "any"` does not exist.** The UI's protocol dropdown shows "any", but in the API a rule that matches any protocol simply **omits** the `protocol` field (the dump shows `protocol: null`). My draft payloads sent `"protocol": "any"` and would have been rejected.
- **Tunnel `addresses` should be omitted**, not sent as an empty array, when the tunnel IP lives on the assigned interface.

It also *confirmed* the thing I was least sure about: a firewall rule whose `source` is an interface ID string (e.g. `"opt1"`) means "that interface's subnets" — exactly the UI's "WG_INTERFACE_X subnets" source.

This dump-first pattern is the single most transferable idea in this article: **your working hand-built config is a canonical API payload reference.** Use it.

## From one script to twenty sites: CSV + idempotency

The single-site script (variables at the top, run once per site) worked on the first live test — script output pasted into the remote router, handshake up immediately. But editing a variables block twenty times is still toil, and rerunning a half-failed script would duplicate objects. So the final tool is CSV-driven and **idempotent**: every object is checked for existence before creation.

```
SITE,DESCR,PORT,PEER_DESCR,PEER_PUB,TUN_NET,LOCAL_IP,REMOTE_IP,MTK_LAN,MTK_LAN_MASK
SITE1,Site 1 Office MikroTik,51820,Site 1 MikroTik,<pubkey>,10.99.99.0,10.99.99.1,10.99.99.2,192.168.88.0,24
```

The existence checks: tunnel by description, peer by tunnel+pubkey, interface by description, gateway by name, route by network, rules by description+interface. Objects that exist print `[skip]`; missing ones print `[new]`. Consequences that matter operationally:

- Rerunning over a fully built CSV is a **no-op audit** of your deployment.
- A run that dies mid-site **resumes** instead of duplicating.
- Keys are only generated for *new* tunnels — reruns can never rotate a working tunnel's keys out from under a live handshake.
- The end-of-run summary lists only newly created tunnels with their pfSense pubkey and port: your exact paste-into-the-remote-router worklist.

Steady state: append a row, run the script, paste one pubkey. Done.

## The gotcha museum

Everything that actually went wrong, so you don't have to rediscover it:

**`wg: command not found` (macOS).** The script generates keypairs locally; macOS doesn't ship wireguard-tools. `brew install wireguard-tools`. The script now guards for this up front — a half-run with an empty private key is worse than a refusal to start. (The API rejected the empty-key tunnel outright, so nothing was created — validation as a safety net.)

**Excel's UTF-8 BOM.** Maintaining the site list in Excel and exporting "CSV UTF-8" prepends an invisible byte-order mark (`EF BB BF`). My header-skip matched the literal string `SITE` — but the first field was actually `<BOM>SITE`, so the script tried to provision a site named "SITE". Diagnosis: `head -1 sites.csv | od -c`.

**BSD `tr` vs the BOM.** The obvious fix — `tr -d '\r\357\273\277'` to strip CRLF and BOM bytes — worked on Linux and silently did nothing on macOS. In a UTF-8 locale, BSD `tr` operates on *characters*, not bytes, and the three BOM bytes form one character (U+FEFF) that the byte-wise octal set doesn't match. The fix is one word: `LC_ALL=C tr -d '\r\357\273\277'`. If you only remember one cross-platform shell trivia item from this article, make it this one.

The boring prevention for both CSV issues: export as plain "CSV (Comma delimited)" instead of "CSV UTF-8". No BOM, nothing to strip. (The script handles both anyway.)

**Wrong package version.** Covered above — `pkg-static` fetch failures almost always mean the filename version doesn't match `/etc/version`.

**Source-port vs destination-port WAN rules.** While reverse-engineering my old config I found the WAN WireGuard rule matched on *source* port range rather than destination. It worked — WireGuard peers send from their own listen port, which happened to fall in the range — but destination-port is the semantically correct and more robust rule. Worth auditing in your own config.

## The remote router side

Each remote WireGuard device (MikroTik in my case) was already configured — endpoint IP, port, tunnel addressing all unchanged from before the incident. Because every rebuilt tunnel has a *new* pfSense keypair, the only change per site is updating the peer's public key. Add a persistent keepalive (~25 s) on any remote that sits behind NAT, since the hub can't initiate to a dynamic peer.

## Closing lessons

1. **The pfSense REST API package turns pfSense into infrastructure you can actually automate.** Every UI page I needed had an endpoint, apply actions included.
2. **Dump before you POST.** A hand-built reference config, read back through the API, is worth more than any documentation.
3. **Idempotency is what makes a script a tool.** The difference between "a script I ran once" and "the way sites get provisioned now" is the existence checks.
4. **Back up `config.xml`.** The entire project exists because a deleted instance had no backup. The rebuilt firewall's config now lands in S3 — and ironically, the API makes that scriptable too. Next time, recovery is one restore. But if you ever do have to rebuild from nothing: it's one CSV and one command now.

*Scripts, example CSV, and README: see the GitHub repo.*
