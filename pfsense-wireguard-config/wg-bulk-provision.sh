#!/bin/sh
# ============================================================
# pfSense WireGuard BULK site provisioning via REST API v2
# CSV-driven + IDEMPOTENT: existing objects are skipped, only
# missing pieces are created. Safe to rerun; add a row to the
# CSV and rerun to provision just the new site.
#
# Usage:   ./wg-bulk-provision.sh sites.csv
#
# CSV columns (comma separated, no commas inside fields,
# lines starting with # and the header line are ignored):
#   SITE,DESCR,PORT,PEER_DESCR,PEER_PUB,TUN_NET,LOCAL_IP,REMOTE_IP,MTK_LAN,MTK_LAN_MASK
# Example row:
#   SITE1,Site 1 Office MikroTik,51820,Site 1 MikroTik,AbCdEf...=,10.99.99.0,10.99.99.1,10.99.99.2,192.168.88.0,24
#
# Existence checks (what makes it idempotent):
#   tunnel        -> matched by descr
#   peer          -> matched by tunnel + publickey
#   interface     -> matched by descr
#   gateway       -> matched by name
#   static route  -> matched by network
#   firewall rule -> matched by descr + interface
# ============================================================

# ---------- GLOBAL ----------
PF="https://YOUR_PFSENSE_IP"
PFUSER="admin"
AWS_NET="172.31.0.0/16"

CSV="${1:?Usage: $0 sites.csv}"
[ -f "$CSV" ] || { echo "!!! CSV not found: $CSV"; exit 1; }
command -v wg >/dev/null 2>&1 || { echo "!!! wireguard-tools not installed ('wg' needed). Aborting."; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "!!! jq not installed. Aborting."; exit 1; }

printf "pfSense password for %s: " "$PFUSER"
stty -echo; read PFPASS; stty echo; printf "\n"

C() { curl -sk -u "$PFUSER:$PFPASS" -H "Content-Type: application/json" "$@"; }

CHECK=$(C "$PF/api/v2/status/system" | jq -r '.code // empty')
[ "$CHECK" = "200" ] || { echo "!!! Auth/connectivity failed (got: ${CHECK:-nothing}). Aborting."; exit 1; }
echo ">>> Auth OK"
echo ""

SUMMARY=""

provision_site() {
  SITE="$1"; DESCR="$2"; PORT="$3"; PEER_DESCR="$4"; PEER_PUB="$5"
  TUN_NET="$6"; LOCAL_IP="$7"; REMOTE_IP="$8"; MTK_LAN="$9"; MTK_LAN_MASK="${10}"
  IF_DESCR="WG_INTERFACE_${SITE}"
  GW_NAME="WG_GW_${SITE}_MK"
  echo "########## SITE: $SITE ##########"

  # ---------- 1) Tunnel (match by descr) ----------
  TUN=$(C "$PF/api/v2/vpn/wireguard/tunnels" \
    | jq -r --arg d "$DESCR" '.data[] | select(.descr == $d) | .name' | head -1)
  if [ -n "$TUN" ]; then
    echo "  [skip] tunnel exists: $TUN"
  else
    PRIVKEY=$(wg genkey)
    PUBKEY=$(echo "$PRIVKEY" | wg pubkey)
    TUN=$(C -X POST "$PF/api/v2/vpn/wireguard/tunnel" -d "{
      \"enabled\": true,
      \"descr\": \"$DESCR\",
      \"listenport\": \"$PORT\",
      \"privatekey\": \"$PRIVKEY\"
    }" | jq -r '.data.name // empty')
    if [ -z "$TUN" ]; then
      echo "  !!! tunnel creation FAILED for $SITE - skipping rest of this site"
      return 1
    fi
    echo "  [new]  tunnel created: $TUN"
    SUMMARY="${SUMMARY}${SITE}: port=${PORT} pfSense_pubkey=${PUBKEY}\n"
  fi

  # ---------- 2) Peer (match by tunnel + publickey) ----------
  PEER_EXISTS=$(C "$PF/api/v2/vpn/wireguard/peers" \
    | jq -r --arg t "$TUN" --arg k "$PEER_PUB" \
      '.data[] | select(.tun == $t and .publickey == $k) | .id' | head -1)
  if [ -n "$PEER_EXISTS" ]; then
    echo "  [skip] peer exists (id $PEER_EXISTS)"
  else
    RESP=$(C -X POST "$PF/api/v2/vpn/wireguard/peer" -d "{
      \"enabled\": true,
      \"tun\": \"$TUN\",
      \"descr\": \"$PEER_DESCR\",
      \"publickey\": \"$PEER_PUB\",
      \"allowedips\": [
        {\"address\": \"${AWS_NET%/*}\", \"mask\": ${AWS_NET#*/}, \"descr\": \"AWS Network\"},
        {\"address\": \"$MTK_LAN\",      \"mask\": $MTK_LAN_MASK, \"descr\": \"Microtik LAN Network\"},
        {\"address\": \"$TUN_NET\",      \"mask\": 30,            \"descr\": \"Tunnel Network\"}
      ]
    }")
    ST=$(echo "$RESP" | jq -r '.status')
    echo "  [new]  peer: $ST"
    if [ "$ST" != "ok" ]; then
      echo "         api says: $(echo "$RESP" | jq -r '.message // "no detail"')"
      echo "  !!! peer creation FAILED for $SITE - skipping rest of this site"
      return 1
    fi
  fi

  # ---------- 3) Apply WireGuard + wait for tun device ----------
  C -X POST "$PF/api/v2/vpn/wireguard/apply" > /dev/null
  i=0; EXISTS=""
  while [ $i -lt 5 ]; do
    EXISTS=$(C "$PF/api/v2/vpn/wireguard/tunnels" \
      | jq -r --arg t "$TUN" '.data[] | select(.name==$t) | .name')
    [ "$EXISTS" = "$TUN" ] && break
    i=$((i+1)); sleep 2
  done
  if [ "$EXISTS" != "$TUN" ]; then
    echo "  !!! tunnel $TUN not visible after apply - skipping rest of this site"
    return 1
  fi

  # ---------- 4) Interface (match by descr) ----------
  IFID=$(C "$PF/api/v2/interfaces" \
    | jq -r --arg d "$IF_DESCR" '.data[] | select(.descr == $d) | .id' | head -1)
  if [ -n "$IFID" ]; then
    echo "  [skip] interface exists: $IF_DESCR ($IFID)"
  else
    n=0
    while [ $n -lt 4 ]; do
      RESP=$(C -X POST "$PF/api/v2/interface" -d "{
        \"if\": \"$TUN\",
        \"descr\": \"$IF_DESCR\",
        \"enable\": true,
        \"typev4\": \"static\",
        \"ipaddr\": \"$LOCAL_IP\",
        \"subnet\": 30,
        \"typev6\": \"none\"
      }")
      IFID=$(echo "$RESP" | jq -r 'if (.data|type)=="object" then (.data.id // empty) else empty end')
      [ -n "$IFID" ] && break
      n=$((n+1))
      echo "  [retry $n/3] interface POST failed: $(echo "$RESP" | jq -r '.message // .status // "unknown"')"
      sleep 3
    done
    if [ -z "$IFID" ]; then
      echo "  !!! interface creation FAILED for $SITE after retries - skipping rest of this site"
      return 1
    fi
    C -X POST "$PF/api/v2/interface/apply" > /dev/null
    echo "  [new]  interface: $IF_DESCR ($IFID)"
  fi

  # ---------- 5) Gateway (match by name) ----------
  GW_EXISTS=$(C "$PF/api/v2/routing/gateways" \
    | jq -r --arg g "$GW_NAME" '.data[] | select(.name == $g) | .name' | head -1)
  if [ -n "$GW_EXISTS" ]; then
    echo "  [skip] gateway exists: $GW_NAME"
  else
    ST=$(C -X POST "$PF/api/v2/routing/gateway" -d "{
      \"name\": \"$GW_NAME\",
      \"interface\": \"$IFID\",
      \"ipprotocol\": \"inet\",
      \"gateway\": \"$REMOTE_IP\",
      \"descr\": \"$DESCR\"
    }" | jq -r '.status')
    echo "  [new]  gateway: $ST"
  fi

  # ---------- 6) Attach gateway to interface (only if not attached) ----------
  CUR_GW=$(C "$PF/api/v2/interfaces" \
    | jq -r --arg d "$IF_DESCR" '.data[] | select(.descr == $d) | .gateway // empty')
  if [ "$CUR_GW" = "$GW_NAME" ]; then
    echo "  [skip] gateway already attached to interface"
  else
    C -X PATCH "$PF/api/v2/interface" -d "{
      \"id\": \"$IFID\",
      \"gateway\": \"$GW_NAME\"
    }" > /dev/null
    C -X POST "$PF/api/v2/interface/apply" > /dev/null
    echo "  [new]  gateway attached to $IF_DESCR"
  fi

  # ---------- 7) Static route (match by network) ----------
  RT_EXISTS=$(C "$PF/api/v2/routing/static_routes" \
    | jq -r --arg n "$MTK_LAN/$MTK_LAN_MASK" '.data[] | select(.network == $n) | .id' | head -1)
  if [ -n "$RT_EXISTS" ]; then
    echo "  [skip] static route exists: $MTK_LAN/$MTK_LAN_MASK"
  else
    ST=$(C -X POST "$PF/api/v2/routing/static_route" -d "{
      \"network\": \"$MTK_LAN/$MTK_LAN_MASK\",
      \"gateway\": \"$GW_NAME\",
      \"descr\": \"Route to $DESCR\"
    }" | jq -r '.status')
    C -X POST "$PF/api/v2/routing/apply" > /dev/null
    echo "  [new]  static route: $ST"
  fi

  # ---------- 8a) FW rule on WG interface (match by descr + interface) ----------
  R1="Default allow $SITE WG to any"
  R1_EXISTS=$(C "$PF/api/v2/firewall/rules" \
    | jq -r --arg d "$R1" --arg i "$IFID" \
      '.data[] | select(.descr == $d and (.interface | index($i))) | .id' | head -1)
  if [ -n "$R1_EXISTS" ]; then
    echo "  [skip] fw rule exists: $R1"
  else
    ST=$(C -X POST "$PF/api/v2/firewall/rule" -d "{
      \"type\": \"pass\",
      \"interface\": [\"$IFID\"],
      \"ipprotocol\": \"inet\",
      \"source\": \"$IFID\",
      \"destination\": \"any\",
      \"descr\": \"$R1\"
    }" | jq -r '.status')
    echo "  [new]  fw rule (wg if): $ST"
  fi

  # ---------- 8b) FW rule on WAN for remote LAN (match by descr + interface) ----------
  R2="Allow traffic from $PEER_DESCR Network"
  R2_EXISTS=$(C "$PF/api/v2/firewall/rules" \
    | jq -r --arg d "$R2" '.data[] | select(.descr == $d and (.interface | index("wan"))) | .id' | head -1)
  if [ -n "$R2_EXISTS" ]; then
    echo "  [skip] fw rule exists: $R2"
  else
    ST=$(C -X POST "$PF/api/v2/firewall/rule" -d "{
      \"type\": \"pass\",
      \"interface\": [\"wan\"],
      \"ipprotocol\": \"inet\",
      \"source\": \"$MTK_LAN/$MTK_LAN_MASK\",
      \"destination\": \"any\",
      \"descr\": \"$R2\"
    }" | jq -r '.status')
    echo "  [new]  fw rule (wan): $ST"
  fi

  C -X POST "$PF/api/v2/firewall/apply" > /dev/null
  echo "  done."
  echo ""
}

# ---------- CSV loop ----------
# Strip Windows/Excel \r line endings and the UTF-8 BOM (EF BB BF)
# that Excel's "CSV UTF-8" format prepends to the first line
TMPCSV=$(mktemp)
LC_ALL=C tr -d '\r\357\273\277' < "$CSV" > "$TMPCSV"

LINENUM=0
while IFS=, read -r F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 REST; do
  LINENUM=$((LINENUM+1))
  # skip blanks, comments, and the header row
  case "$F1" in ""|\#*|SITE) continue ;; esac
  if [ -z "$F10" ]; then
    echo "!!! line $LINENUM malformed (need 10 columns) - skipped: $F1"
    continue
  fi
  provision_site "$F1" "$F2" "$F3" "$F4" "$F5" "$F6" "$F7" "$F8" "$F9" "$F10"
done < "$TMPCSV"
rm -f "$TMPCSV"

unset PFPASS
echo "=================================================="
echo "NEW tunnels created this run (paste pubkey into each MikroTik):"
if [ -n "$SUMMARY" ]; then printf "$SUMMARY"; else echo "(none - everything already existed)"; fi