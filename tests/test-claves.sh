#!/bin/bash
# Claves SSH pegadas (separar_claves + bucle de ask_auth_mode) y vaciado de la
# entrada antes de cada pregunta (preg).
# Uso: bash tests/test-claves.sh deploy-vm.sh
set -Eeuo pipefail
SRC="$(cd "$(dirname "${1:?ruta a deploy-vm.sh}")" && pwd)/$(basename "$1")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

GREEN=""; YELLOW=""; RED=""; BLUE=""; CYAN=""; NC=""; BOLD=""; DIM=""
eval "$(sed -n '/^seccion()/,/^}/p; /^separar_claves()/,/^}/p; /^preg()/,/^}/p; /^ask_auth_mode()/,/^}/p' "$SRC")"

FALLOS=0
ok()  { echo "  [PASS] $1"; }
mal() { echo "  [FAIL] $1"; FALLOS=$((FALLOS+1)); }

ssh-keygen -q -t ed25519 -N "" -C "" -f "$T/a" ; ssh-keygen -q -t rsa -b 2048 -N "" -C "" -f "$T/b"
A=$(cut -d' ' -f1,2 "$T/a.pub"); B=$(cut -d' ' -f1,2 "$T/b.pub")

echo "== separar_claves =="
probar() {  # descripcion  linea  claves-esperadas...
    local d="$1" l="$2"; shift 2
    local got; got=$(separar_claves "$l")
    [ "$got" = "$(printf '%s\n' "$@")" ] && ok "$d" || { mal "$d"; printf '    obtenido: %s\n' "$got"; }
}
probar "una clave con comentario"        "$A Ana"                       "$A Ana"
probar "dos claves separadas por coma"   "$A Ana, $B Beto"              "$A Ana" "$B Beto"
probar "dos claves sin comentario, ;"    "$A;$B"                        "$A" "$B"
probar "espacios y coma final"           "  $A Ana ,  "                 "$A Ana"
probar "comentario con espacios"         "$A Ana Perez, $B"             "$A Ana Perez" "$B"

echo "== ask_auth_mode modo 2 con dos claves en una línea =="
SSH_KEYS=(); AUTH_MODE=""
printf '2\n%s\n\n' "$A Ana, $B Beto" > "$T/in"
ask_auth_mode < "$T/in" > "$T/out" 2>&1
sed 's/^/    /' "$T/out" | tail -3
[ "${#SSH_KEYS[@]}" -eq 2 ] && ok "dos claves agregadas" || mal "claves: ${#SSH_KEYS[@]}"
[ "${SSH_KEYS[0]:-}" = "$A Ana" ] && [ "${SSH_KEYS[1]:-}" = "$B Beto" ] && ok "cada una con su comentario" || mal "contenido: ${SSH_KEYS[*]:-}"
[ "$PERMIT_ROOT_LOGIN" = "prohibit-password" ] && ok "modo 2: prohibit-password" || mal "PERMIT_ROOT_LOGIN=$PERMIT_ROOT_LOGIN"

echo "== ask_auth_mode: una clave rota entre dos buenas =="
SSH_KEYS=()
printf '2\n%s\n\n' "$A Ana, ssh-ed25519 AAAAroto Mal, $B Beto" > "$T/in"
ask_auth_mode < "$T/in" > "$T/out" 2>&1
[ "${#SSH_KEYS[@]}" -eq 2 ] && grep -q "No parece una clave" "$T/out" && ok "la rota se ignora, las buenas entran" || mal "claves: ${#SSH_KEYS[@]}"

echo "== vaciado de entrada (el bucle de preg) =="
# Mismo bucle que preg, sin la guarda de terminal: lo que ya está en cola se descarta
printf '\n1\n' > "$T/cola"
R=$( { while IFS= read -r -t 0.05 -n 4096 _x; do :; done; IFS= read -r -t 0.2 y || true; echo "[$y]"; } < "$T/cola")
[ "$R" = "[]" ] && ok "el Enter y el 1 en cola se descartan" || mal "quedó: $R"
# Sin terminal (pruebas con respuestas en cola) preg no descarta nada
R=$( { preg "X" >/dev/null; IFS= read -r y; echo "[$y]"; } < <(printf 'respuesta\n'))
[ "$R" = "[respuesta]" ] && ok "sin terminal no se descarta nada" || mal "sin terminal: $R"

echo
[ "$FALLOS" -eq 0 ] && echo "[OK] Claves y vaciado de entrada correctos." || { echo "[ERROR] $FALLOS comprobaciones fallaron."; exit 1; }
