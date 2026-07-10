#!/bin/sh
# ============================================================
# pfSense WireGuard site provisioning via REST API v2 (pfrest)
# Auth: local admin username/password (Basic auth).
# Password is prompted at runtime - never stored in the script.
#
# Flow: tunnel -> peer -> WG apply -> (wait for tun device) ->
#       interface -> gateway -> attach gw to interface ->
#       static route -> firewall rules -> apply
# Requires: curl, jq, wg (wireguard-tools) on the machine running this.
# ============================================================

# ---------- GLOBAL (same for all sites) ----------
PF="https://YOUR_PFSENSE_IP"      # pfSense GUI base URL (incl. port if non-443)
PFUSER="admin"                    # local pfSense username
AWS_NET="172.31.0.0/16"           # AWS VPC network (constant across sites)

# ---------- PER-SITE VARIABLES (edit these per MikroTik) ----------
SITE="SITE1"                    # short site tag used in names
DESCR="Site 1 Office MikroTik"     # tunnel + gateway description
PORT="51820"                      # unique WG listen port per site
PEER_DESCR="Site 1 MikroTik"
PEER_PUB="PASTE_REMOTE_ROUTER_PUBKEY_HERE"   # MikroTik's WG public key
TUN_NET="10.99.99.0"              # tunnel /30 network address
LOCAL_IP="10.99.99.1"             # pfSense side of the /30
REMOTE_IP="10.99.99.2"            # MikroTik side of the /30 (= gateway IP)
MTK_LAN="192.168.88.0"            # MikroTik LAN network
MTK_LAN_MASK="24"

IF_DESCR="WG_INTERFACE_${SITE}"
GW_NAME="WG_GW_${SITE}_MK"

# ---------- Prompt for password (silent, not echoed) ----------
printf "pfSense password for %s: " "$PFUSER"
stty -echo; read PFPASS; stty echo; printf "\n"

C() { curl -sk -u "$PFUSER:$PFPASS" -H "Content-Type: application/json" "$@"; }

# ---------- Sanity check: auth works before we touch anything ----------
CHECK=$(C "$PF/api/v2/status/system" | jq -r '.code // empty')
if [ "$CHECK" != "200" ]; then
  echo "!!! Auth or connectivity check failed (got: ${CHECK:-no response}). Aborting."
  exit 1
fi
echo ">>> Auth OK"

# ---------- 0) Generate keypair for this tunnel ----------
PRIVKEY=$(wg genkey)
PUBKEY=$(echo "$PRIVKEY" | wg pubkey)

# ---------- 1) Create WireGuard tunnel ----------
TUN=$(C -X POST "$PF/api/v2/vpn/wireguard/tunnel" -d "{
  \"enabled\": true,
  \"descr\": \"$DESCR\",
  \"listenport\": \"$PORT\",
  \"privatekey\": \"$PRIVKEY\"
}" | jq -r '.data.name')
if [ -z "$TUN" ] || [ "$TUN" = "null" ]; then
  echo "!!! Tunnel creation failed. Aborting."; exit 1
fi
echo ">>> Tunnel created: $TUN"
# 'addresses' omitted on purpose (dump shows null): the tunnel IP
# (10.99.99.x/30) lives on the assigned pfSense interface instead.

# ---------- 2) Add peer (dynamic endpoint: MikroTik initiates) ----------
C -X POST "$PF/api/v2/vpn/wireguard/peer" -d "{
  \"enabled\": true,
  \"tun\": \"$TUN\",
  \"descr\": \"$PEER_DESCR\",
  \"publickey\": \"$PEER_PUB\",
  \"allowedips\": [
    {\"address\": \"${AWS_NET%/*}\", \"mask\": ${AWS_NET#*/}, \"descr\": \"AWS Network\"},
    {\"address\": \"$MTK_LAN\",      \"mask\": $MTK_LAN_MASK, \"descr\": \"Microtik LAN Network\"},
    {\"address\": \"$TUN_NET\",      \"mask\": 30,            \"descr\": \"Tunnel Network\"}
  ]
}" | jq -r '"peer: " + .status'

# ---------- 3) Apply WireGuard changes (creates the tun device) ----------
C -X POST "$PF/api/v2/vpn/wireguard/apply" > /dev/null
echo ">>> WireGuard applied"

# ---------- 3b) Guard: wait until the tun device exists ----------
i=0
while [ $i -lt 5 ]; do
  EXISTS=$(C "$PF/api/v2/vpn/wireguard/tunnels" \
    | jq -r --arg t "$TUN" '.data[] | select(.name==$t) | .name')
  [ "$EXISTS" = "$TUN" ] && break
  i=$((i+1)); sleep 2
done
if [ "$EXISTS" != "$TUN" ]; then
  echo "!!! Tunnel $TUN not visible after apply. Aborting before interface step."
  exit 1
fi

# ---------- 4) Assign + configure interface (static IPv4, no gw yet) ----------
IFID=$(C -X POST "$PF/api/v2/interface" -d "{
  \"if\": \"$TUN\",
  \"descr\": \"$IF_DESCR\",
  \"enable\": true,
  \"typev4\": \"static\",
  \"ipaddr\": \"$LOCAL_IP\",
  \"subnet\": 30,
  \"typev6\": \"none\"
}" | jq -r '.data.id')
C -X POST "$PF/api/v2/interface/apply" > /dev/null
echo ">>> Interface assigned: $IF_DESCR (id: $IFID)"

# ---------- 5) Create gateway on that interface ----------
C -X POST "$PF/api/v2/routing/gateway" -d "{
  \"name\": \"$GW_NAME\",
  \"interface\": \"$IFID\",
  \"ipprotocol\": \"inet\",
  \"gateway\": \"$REMOTE_IP\",
  \"descr\": \"$DESCR\"
}" | jq -r '"gateway: " + .status'

# ---------- 6) Attach gateway as interface upstream gateway ----------
C -X PATCH "$PF/api/v2/interface" -d "{
  \"id\": \"$IFID\",
  \"gateway\": \"$GW_NAME\"
}" > /dev/null
C -X POST "$PF/api/v2/interface/apply" > /dev/null
echo ">>> Gateway $GW_NAME attached to $IF_DESCR"

# ---------- 7) Static route to MikroTik LAN ----------
C -X POST "$PF/api/v2/routing/static_route" -d "{
  \"network\": \"$MTK_LAN/$MTK_LAN_MASK\",
  \"gateway\": \"$GW_NAME\",
  \"descr\": \"Route to $DESCR\"
}" | jq -r '"static route: " + .status'
C -X POST "$PF/api/v2/routing/apply" > /dev/null

# ---------- 8) Firewall rules ----------
# 8a) WG interface tab: default allow (source = interface subnets)
C -X POST "$PF/api/v2/firewall/rule" -d "{
  \"type\": \"pass\",
  \"interface\": [\"$IFID\"],
  \"ipprotocol\": \"inet\",
  \"source\": \"$IFID\",
  \"destination\": \"any\",
  \"descr\": \"Default allow LAN to any rule\"
}" | jq -r '"fw rule (wg if): " + .status'

# 8b) WAN tab: allow traffic from this MikroTik LAN
C -X POST "$PF/api/v2/firewall/rule" -d "{
  \"type\": \"pass\",
  \"interface\": [\"wan\"],
  \"ipprotocol\": \"inet\",
  \"source\": \"$MTK_LAN/$MTK_LAN_MASK\",
  \"destination\": \"any\",
  \"descr\": \"Allow traffic from $PEER_DESCR Network\"
}" | jq -r '"fw rule (wan): " + .status'

C -X POST "$PF/api/v2/firewall/apply" > /dev/null
echo ">>> Firewall rules applied"

unset PFPASS
echo ""
echo "=== DONE: $SITE ==="
echo "Paste this pfSense public key into the MikroTik peer config: $PUBKEY"
echo "MikroTik should connect to port: $PORT"
