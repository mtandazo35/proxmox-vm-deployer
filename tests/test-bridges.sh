#!/bin/bash
# Detección de bridges (list_bridges + ask_network) con la API y /sys simulados.
# Cubre el fallo de la v8.9: un bridge sin enlace (DOWN) desaparecía de la lista.
# Uso: bash tests/test-bridges.sh deploy-vm.sh
set -Eeuo pipefail
SRC="$(cd "$(dirname "${1:?ruta a deploy-vm.sh}")" && pwd)/$(basename "$1")"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/sys"

# /sys/class/net simulado: nombre operstate flags
red() { mkdir -p "$T/sys/$1"; echo "$2" > "$T/sys/$1/operstate"; echo "$3" > "$T/sys/$1/flags"; }
red vmbr0  up      0x1003
red vmbr1  down    0x1003   # interno, sin enlace: antes no salía
red vmbr10 down    0x1002   # apagado (ifdown)
red ovs0   unknown 0x1003
red vnet5  up      0x1003
# vmbr2 está en la API pero no en el kernel (cambio sin aplicar): no debe salir

cat > "$T/bin/pvesh" <<'EOF'
#!/bin/bash
case "$*" in
  *"/nodes/localhost/network"*)
    echo '[{"iface":"vmbr1","type":"bridge","comments":"LAN interna\n"},
           {"iface":"vmbr10","type":"bridge"},
           {"iface":"vmbr0","type":"bridge","bridge_vlan_aware":1,"cidr":"192.0.2.2/30","comments":"WAN"},
           {"iface":"vmbr2","type":"bridge","comments":"pendiente"},
           {"iface":"ovs0","type":"OVSBridge"}]' ;;
  *"/cluster/sdn/vnets"*) echo '[{"vnet":"vnet5","zone":"zona1","alias":"clientes"},{"vnet":"vnet9","zone":"zona1"}]' ;;
  *) echo '{}' ;;
esac
EOF
cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
echo "vmbr0            UP             aa:bb:cc:dd:ee:ff <BROADCAST,MULTICAST,UP,LOWER_UP>"
echo "vmbr1            DOWN           aa:bb:cc:dd:ee:01 <NO-CARRIER,BROADCAST,MULTICAST,UP>"
echo "vmbr3            DOWN           aa:bb:cc:dd:ee:03 <BROADCAST,MULTICAST>"
echo "vmbr0v81         UP             aa:bb:cc:dd:ee:02 <BROADCAST,MULTICAST,UP,LOWER_UP>"
echo "docker0          UP             aa:bb:cc:dd:ee:04 <BROADCAST,MULTICAST,UP,LOWER_UP>"
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" SYS_NET="$T/sys"

GREEN=""; YELLOW=""; RED=""; BLUE=""; CYAN=""; NC=""
eval "$(sed -n '/^seccion()/,/^}/p; /^preg()/,/^}/p' "$SRC")"
eval "$(sed -n '/^list_bridges()/,/^}/p; /^vlan_cabe()/,/^}/p' "$SRC")"
eval "$(sed -n '/^ask_network()/,/^}/p' "$SRC")"
valid_ipv4() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
valid_cidr() { [[ "$1" =~ ^[0-9]+$ ]]; }
valid_ipv6_addr() { return 1; }; valid_ipv6_cidr() { return 1; }

FALLOS=0
ok()  { echo "  [PASS] $1"; }
mal() { echo "  [FAIL] $1"; FALLOS=$((FALLOS+1)); }
esperar() { grep -qF -- "$2" <<<"$3" && ok "$1" || mal "$1 (falta: $2)"; }
no_esperar() { grep -qF -- "$2" <<<"$3" && mal "$1 (sobra: $2)" || ok "$1"; }

echo "== list_bridges con la API =="
L=$(list_bridges)
echo "$L" | sed 's/\t/ | /g; s/^/    /'
esperar "vmbr1 sin enlace aparece"          $'vmbr1\tsin enlace\tLinux\t-\tLAN interna\tbridge' "$L"
esperar "vmbr0 VLAN-aware con IP y nota"    $'vmbr0\tactivo\tLinux VLAN\t192.0.2.2/30\tWAN\tbridge' "$L"
esperar "vmbr10 apagado"                    $'vmbr10\tapagado' "$L"
esperar "OVS listado"                       $'ovs0\tactivo\tOVS' "$L"
esperar "vnet SDN con zona y alias"         $'vnet5\tactivo\tSDN\t-\tzona zona1 - clientes\tvnet' "$L"
no_esperar "vmbr2 sin aplicar fuera"        "vmbr2" "$L"
no_esperar "vnet9 sin aplicar fuera"        "vnet9" "$L"
[ "$(echo "$L" | cut -f1 | tr '\n' ' ')" = "ovs0 vmbr0 vmbr1 vmbr10 vnet5 " ] \
    && ok "orden natural (vmbr1 antes que vmbr10)" || mal "orden: $(echo "$L" | cut -f1 | tr '\n' ' ')"

# ask_network en el shell actual (no en $(...)) para leer BRIDGE y VLAN_TAG después.
# read -p no imprime la pregunta sin terminal: se comprueba el resultado, no el texto.
correr() { VLAN_TAG=""; IPV6_CONFIGURED=false; printf "$1" > "$T/in"; ask_network < "$T/in" > "$T/out" 2>&1; OUT=$(cat "$T/out"); }

echo "== ask_network: índice inválido y luego vmbr1 con VLAN 81 =="
correr '9\n3\n81\n192.0.2.10\n29\n192.0.2.9\n\n\n'
sed 's/^/    /' "$T/out" | head -12
esperar "índice fuera de rango re-pregunta" "Elige un número del 1 al 5" "$OUT"
esperar "aviso de bridge sin enlace"        "vmbr1 no tiene enlace" "$OUT"
[ "$BRIDGE" = vmbr1 ] && ok "BRIDGE=vmbr1" || mal "BRIDGE=$BRIDGE"
[ "$VLAN_TAG" = ",tag=81" ] && ok "VLAN_TAG=,tag=81" || mal "VLAN_TAG=$VLAN_TAG"

echo "== ask_network: Enter elige vmbr0 aunque no sea el primero =="
correr '\n\n192.0.2.10\n29\n192.0.2.9\n\n\n'
[ "$BRIDGE" = vmbr0 ] && ok "por defecto BRIDGE=vmbr0" || mal "por defecto BRIDGE=$BRIDGE"
[ -z "$VLAN_TAG" ] && ok "sin VLAN con Enter" || mal "VLAN_TAG=$VLAN_TAG"

echo "== ask_network: vnet SDN no pregunta VLAN =="
correr '5\n192.0.2.10\n29\n192.0.2.9\n\n\n'
esperar "info de vnet"                      "es una vnet SDN" "$OUT"
[ "$BRIDGE" = vnet5 ] && [ -z "$VLAN_TAG" ] && [ "$IPV4_VAL" = 192.0.2.10 ] \
    && ok "vnet5 sin tag; la siguiente respuesta fue la IP" || mal "BRIDGE=$BRIDGE VLAN_TAG=$VLAN_TAG IPV4=$IPV4_VAL"

echo "== vlan_cabe: subinterfaz <puerto>.<vlan> de más de 15 caracteres =="
puerto() { mkdir -p "$T/sys/$1/brif/$2" "$T/sys/$1/bridge"; echo "$3" > "$T/sys/$1/bridge/vlan_filtering"; }
puerto vmbr1  enx9c69d3a95b83 0      # tarjeta USB, bridge no VLAN-aware
puerto vmbr1  tap114i0        0      # los tap de las VMs no cuentan
puerto vmbr0  enx9c69d3a95b83 1      # mismo puerto, pero VLAN-aware: sin subinterfaz
puerto vmbr10 eno1            0
vlan_cabe vmbr1 81 >/dev/null 2>&1 && mal "vmbr1 VLAN 81 debía rechazarse" || ok "vmbr1 (enx… no aware) VLAN 81 rechazada"
M=$(vlan_cabe vmbr1 81 2>&1 || true)
esperar "explica el nombre y el límite"     "enx9c69d3a95b83.81» (18 caracteres" "$M"
esperar "propone marcar VLAN aware"         "VLAN aware" "$M"
vlan_cabe vmbr0 81 >/dev/null 2>&1 && ok "bridge VLAN-aware: cualquier VLAN vale" || mal "vmbr0 aware rechazada"
vlan_cabe vmbr10 4094 >/dev/null 2>&1 && ok "eno1.4094 cabe (9 caracteres)" || mal "vmbr10 rechazada"
vlan_cabe vnet5 81 >/dev/null 2>&1 && ok "sin puertos conocidos: no bloquea" || mal "vnet5 rechazada"

echo "== ask_network: VLAN que no cabe, re-pregunta y se deja sin VLAN =="
correr '3\n81\n\n192.0.2.10\n29\n192.0.2.9\n\n\n'
esperar "avisa en la pregunta de VLAN"      "no es VLAN-aware" "$OUT"
[ "$BRIDGE" = vmbr1 ] && [ -z "$VLAN_TAG" ] && [ "$IPV4_VAL" = 192.0.2.10 ] \
    && ok "re-preguntó y quedó sin VLAN" || mal "BRIDGE=$BRIDGE VLAN_TAG=$VLAN_TAG IPV4=$IPV4_VAL"

echo "== respaldo sin API (pvesh falla) =="
printf '#!/bin/bash\nexit 1\n' > "$T/bin/pvesh"
L=$(list_bridges)
echo "$L" | sed 's/\t/ | /g; s/^/    /'
esperar "vmbr1 DOWN aparece en respaldo"    $'vmbr1\tsin enlace' "$L"
esperar "vmbr3 admin-down = apagado"        $'vmbr3\tapagado' "$L"
no_esperar "vmbr0v81 fuera"                 "vmbr0v81" "$L"
no_esperar "docker0 fuera"                  "docker0" "$L"

echo
[ "$FALLOS" -eq 0 ] && echo "[OK] Detección de bridges correcta." || { echo "[ERROR] $FALLOS comprobaciones fallaron."; exit 1; }
