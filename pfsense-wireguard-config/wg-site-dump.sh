#!/bin/sh
# ============================================================
# pfSense WireGuard site DUMP script (read-only, all GETs)
# Auth: local admin username/password, prompted at runtime.
#
# Usage:  ./wg-site-dump.sh tun_wg0 WG_INTERFACE_SITE1 WG_GW_SITE1_MK
#         arg1 = tunnel name
#         arg2 = interface description
#         arg3 = gateway name
# Requires: curl, jq
# ============================================================

PF="https://YOUR_PFSENSE_IP"
PFUSER="admin"

TUN="${1:-tun_wg0}"
IF_DESCR="${2:-WG_INTERFACE_SITE1}"
GW_NAME="${3:-WG_GW_SITE1_MK}"

printf "pfSense password for %s: " "$PFUSER"
stty -echo; read PFPASS; stty echo; printf "\n"

C() { curl -sk -u "$PFUSER:$PFPASS" "$@"; }

OUT="dump_${TUN}"
mkdir -p "$OUT"

echo "=== 1) Tunnel: $TUN ==="
C "$PF/api/v2/vpn/wireguard/tunnels" \
  | jq --arg t "$TUN" '.data[] | select(.name == $t)' \
  | tee "$OUT/1_tunnel.json"

echo "=== 2) Peer(s) on $TUN ==="
C "$PF/api/v2/vpn/wireguard/peers" \
  | jq --arg t "$TUN" '.data[] | select(.tun == $t)' \
  | tee "$OUT/2_peers.json"

echo "=== 3) Interface: $IF_DESCR ==="
C "$PF/api/v2/interfaces" \
  | jq --arg d "$IF_DESCR" '.data[] | select(.descr == $d)' \
  | tee "$OUT/3_interface.json"

IFID=$(jq -r '.id // .if // empty' "$OUT/3_interface.json" | head -1)
echo ">>> internal interface id: $IFID"

echo "=== 4) Gateway: $GW_NAME ==="
C "$PF/api/v2/routing/gateways" \
  | jq --arg g "$GW_NAME" '.data[] | select(.name == $g)' \
  | tee "$OUT/4_gateway.json"

echo "=== 5) Static route(s) via $GW_NAME ==="
C "$PF/api/v2/routing/static_routes" \
  | jq --arg g "$GW_NAME" '.data[] | select(.gateway == $g)' \
  | tee "$OUT/5_static_routes.json"

echo "=== 6) Firewall rules on $IF_DESCR + related WAN rules ==="
C "$PF/api/v2/firewall/rules" \
  | jq --arg i "$IFID" '.data[] | select(.interface | index($i))' \
  | tee "$OUT/6_rules_wg_interface.json"

C "$PF/api/v2/firewall/rules" \
  | jq '.data[] | select((.interface | index("wan")) and
        ((.descr // "") | test("[Ww]ireguard|Microtik")))' \
  | tee "$OUT/6_rules_wan.json"

unset PFPASS
echo ""
echo "=== Saved to ./$OUT/ — diff these against the provision script payloads ==="
