#!/bin/bash
# Prepara la instancia de la plataforma en este servidor. Idempotente: se puede repetir.
#
#   scripts/instalar.sh
#
# 1. Crea .env desde .env.example si no existe (permisos 600).
# 2. Genera las contraseñas vacías de los motores y la de restic.
# 3. Comprueba que la subred del borde no choca con otra red Docker.
# 4. Valida docker compose.
#
# No arranca nada ni toca Cloudflare: después, rellena TUNNEL_TOKEN y sigue el README.

set -euo pipefail
INFRA_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="$INFRA_DIR/.env"
cd "$INFRA_DIR"

log() { printf '  %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

command -v docker >/dev/null || die "falta Docker"
docker compose version >/dev/null 2>&1 || die "falta el plugin docker compose"
command -v openssl >/dev/null || die "falta openssl"

umask 077
if [ ! -f "$ENV_FILE" ]; then
    cp .env.example "$ENV_FILE"
    log ".env creado desde .env.example: revisa PLATAFORMA, TRAEFIK_TIER, COMPOSE_PROFILES y EDGE_*"
fi
chmod 600 "$ENV_FILE"

# Rellena una variable vacía con un valor aleatorio (hex: sin caracteres que rompan bash ni URLs).
generar() {
    local var="$1"
    if grep -qE "^${var}=$" "$ENV_FILE"; then
        local valor
        valor="$(openssl rand -hex 24)"
        # sed portable (macOS y Linux): archivo temporal en lugar de -i.
        sed "s|^${var}=$|${var}=${valor}|" "$ENV_FILE" > "$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        log "$var generada"
    fi
}
# EXTRA_SECRETS: contraseñas de los servicios propios de la plataforma (docker-compose.override.yml),
# separadas por comas, que también se generan si están vacías.
extra="$(sed -n 's/^EXTRA_SECRETS=//p' "$ENV_FILE")"
for v in MYSQL_ROOT_PASSWORD POSTGRES_PASSWORD MONGO_ROOT_PASSWORD REDIS_PASSWORD ${extra//,/ }; do
    generar "$v"
done

# shellcheck disable=SC1090
. "$ENV_FILE"
: "${PLATAFORMA:?falta PLATAFORMA en .env}"
[ "$PLATAFORMA" != "ejemplo" ] || die "cambia PLATAFORMA en .env (sigue siendo «ejemplo»)"
DATA_DIR="${DATA_DIR:-}"
[ -n "$DATA_DIR" ] || DATA_DIR="$(dirname "$INFRA_DIR")/${PLATAFORMA}-data"

mkdir -p "$DATA_DIR/secrets" "$DATA_DIR/backups"
if [ ! -s "$DATA_DIR/secrets/restic-password" ]; then
    openssl rand -base64 48 > "$DATA_DIR/secrets/restic-password"
    log "contraseña de restic generada en $DATA_DIR/secrets/restic-password: GUÁRDALA FUERA DE ESTE SERVIDOR"
fi
chmod 600 "$DATA_DIR/secrets/restic-password"

# La subred del borde no puede coincidir con la de otra red (otra plataforma del mismo servidor).
propia="${PLATAFORMA}_edge"
while read -r red; do
    [ "$red" = "$propia" ] && continue
    for s in $(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$red" 2>/dev/null); do
        [ "$s" = "$EDGE_SUBNET" ] && die "EDGE_SUBNET=$EDGE_SUBNET ya la usa la red $red: elige otra /29"
    done
done < <(docker network ls --format '{{.Name}}')

docker compose config -q || die "docker compose config falla: revisa .env"
[ -n "${TUNNEL_TOKEN:-}" ] || log "AVISO: TUNNEL_TOKEN vacío; el perfil tunnel no conectará (docs/cloudflare.md)"

echo "Listo: $PLATAFORMA preparada. Siguiente: docker compose up -d"
