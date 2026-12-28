#!/usr/bin/env bash
# Instala Engram Cloud en este stack (uso: make install-engram-cloud).
#
#  1. Completa el .env: crea las variables que faltan, rellena las que están
#     vacías y respeta las que ya tienen valor. Los secretos se generan solos.
#  2. Crea (o sincroniza) el usuario y la base de Engram en el Postgres del stack.
#  3. Levanta el servicio (perfil "engram") y comprueba que responde.
#
# Es idempotente: se puede repetir sin cambiar lo que ya está configurado.
#
# Variables de entorno para pruebas:
#   ENV_FILE=<ruta>   usa otro archivo en lugar de .env
#   SKIP_DOCKER=1     solo completa el .env (no toca la base ni los contenedores)
#   SKIP_SERVICE=1    configura .env y base, pero no levanta el servicio
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$PROJECT_DIR/.env}"
EXAMPLE_FILE="$PROJECT_DIR/.env.example"
SKIP_DOCKER="${SKIP_DOCKER:-0}"
SKIP_SERVICE="${SKIP_SERVICE:-0}"

if [ ! -f "$ENV_FILE" ]; then
    echo "ℹ️  No existe $ENV_FILE; se crea desde .env.example."
    cp "$EXAMPLE_FILE" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
fi

# --- Utilidades sobre el .env --------------------------------------------

# Valor actual de una variable (última aparición; vacío si no existe).
get_var() {
    awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }' "$ENV_FILE"
}

has_var() {
    grep -q "^$1=" "$ENV_FILE"
}

# Escribe NAME=VALUE: añade la línea si falta o sustituye una línea vacía.
set_var() {
    local name="$1" value="$2" tmp
    tmp="$(mktemp "${ENV_FILE}.XXXXXX")"
    # Conserva los permisos del original.
    chmod --reference="$ENV_FILE" "$tmp" 2>/dev/null || chmod "$(stat -f '%Lp' "$ENV_FILE" 2>/dev/null || echo 600)" "$tmp"
    if has_var "$name"; then
        awk -v k="$name" -v v="$value" '
            index($0, k "=") == 1 && !done { print k "=" v; done = 1; next }
            { print }' "$ENV_FILE" > "$tmp"
    else
        cat "$ENV_FILE" > "$tmp"
        [ -n "$(tail -c1 "$ENV_FILE")" ] && echo >> "$tmp"
        echo "$name=$value" >> "$tmp"
    fi
    mv "$tmp" "$ENV_FILE"
}

# ensure_var NAME VALOR  -> fija VALOR solo si la variable no existe o está vacía.
ensure_var() {
    local name="$1" value="$2" current
    if has_var "$name"; then
        current="$(get_var "$name")"
        if [ -n "$current" ]; then
            echo "  = $name (ya tiene valor, se respeta)"
            return 0
        fi
        set_var "$name" "$value"
        echo "  ~ $name (estaba vacía, se rellena)"
    else
        set_var "$name" "$value"
        echo "  + $name (no existía, se registra)"
    fi
}

gen_secret() { openssl rand -hex "$1"; }

# --- 1. Completar el .env -----------------------------------------------
echo "🔧 Completando $(basename "$ENV_FILE")..."
ensure_var SUBDOMAIN_ENGRAM engram
ensure_var ENGRAM_VERSION v3.7.1
ensure_var ENGRAM_DB_NAME engram_cloud
ensure_var ENGRAM_DB_USER engram
ensure_var ENGRAM_DB_PASSWORD "$(gen_secret 24)"
ensure_var ENGRAM_CLOUD_TOKEN "$(gen_secret 32)"
ensure_var ENGRAM_JWT_SECRET "$(gen_secret 32)"
ensure_var ENGRAM_CLOUD_TOKEN_PEPPER "$(gen_secret 32)"
ensure_var ENGRAM_CLOUD_ALLOWED_PROJECTS "engram-stack,ideasfarm,infinyti,seolab"

if [ "$SKIP_DOCKER" = "1" ]; then
    echo "✅ .env completado (SKIP_DOCKER=1: no se toca la base ni los contenedores)."
    exit 0
fi

# --- 2. Base de datos ---------------------------------------------------
PROJECT_NAME="$(get_var COMPOSE_PROJECT_NAME)"
POSTGRES_CONTAINER="${PROJECT_NAME}-postgres"
PG_SUPERUSER="$(get_var POSTGRES_USER)"; PG_SUPERUSER="${PG_SUPERUSER:-postgres}"
PG_SUPERPASS="$(get_var POSTGRES_PASSWORD)"; PG_SUPERPASS="${PG_SUPERPASS:-root_password}"
DB_NAME="$(get_var ENGRAM_DB_NAME)"
DB_USER="$(get_var ENGRAM_DB_USER)"
DB_PASS="$(get_var ENGRAM_DB_PASSWORD)"

# Los nombres van dentro de SQL: solo se admiten identificadores simples.
for ident in "$DB_NAME" "$DB_USER"; do
    if ! [[ "$ident" =~ ^[a-z_][a-z0-9_]*$ ]]; then
        echo "❌ '$ident' no es un nombre válido (usa minúsculas, números y _)." >&2
        exit 1
    fi
done
# La contraseña va dentro de una URL y de un literal SQL: solo hexadecimal.
if ! [[ "$DB_PASS" =~ ^[A-Za-z0-9]+$ ]]; then
    echo "❌ ENGRAM_DB_PASSWORD solo puede tener letras y números (va dentro de una URL)." >&2
    exit 1
fi

if [ -z "$(docker ps -q -f "name=^${POSTGRES_CONTAINER}$")" ]; then
    echo "❌ El contenedor $POSTGRES_CONTAINER no está en ejecución. Levanta el núcleo con 'make up-core'." >&2
    exit 1
fi

psql_run() {
    docker exec -i -e PGPASSWORD="$PG_SUPERPASS" "$POSTGRES_CONTAINER" \
        psql -U "$PG_SUPERUSER" -v ON_ERROR_STOP=1 -t -A "$@"
}

echo "🗄️  Configurando la base de datos en $POSTGRES_CONTAINER..."
if [ "$(psql_run -d postgres -c "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'")" = "1" ]; then
    psql_run -d postgres -c "ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}'" > /dev/null
    echo "  = usuario ${DB_USER} existe (contraseña sincronizada con el .env)"
else
    psql_run -d postgres -c "CREATE ROLE ${DB_USER} WITH LOGIN PASSWORD '${DB_PASS}'" > /dev/null
    echo "  + usuario ${DB_USER} creado"
fi
if [ "$(psql_run -d postgres -c "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'")" = "1" ]; then
    echo "  = base ${DB_NAME} existe"
else
    psql_run -d postgres -c "CREATE DATABASE ${DB_NAME} OWNER ${DB_USER}" > /dev/null
    echo "  + base ${DB_NAME} creada"
fi

if [ "$SKIP_SERVICE" = "1" ]; then
    echo "✅ .env y base de datos listos (SKIP_SERVICE=1: no se levanta el servicio)."
    exit 0
fi

# --- 3. Servicio --------------------------------------------------------
echo "🚀 Levantando engram-cloud..."
cd "$PROJECT_DIR"
docker compose --profile engram up -d engram-cloud

ENGRAM_CONTAINER="${PROJECT_NAME}-engram-cloud"
echo "⏳ Esperando a que responda (/health)..."
healthy=false
for _ in $(seq 1 30); do
    # El Postgres (alpine) comparte red con el servicio y trae wget.
    if docker exec "$POSTGRES_CONTAINER" wget -qO- http://engram-cloud:18080/health 2>/dev/null | grep -q '"status"'; then
        healthy=true
        break
    fi
    sleep 2
done

if [ "$healthy" = "true" ]; then
    echo "✅ Engram Cloud responde en la red interna."
else
    echo "⚠️  No respondió a /health en 60 s. Últimas líneas del log:" >&2
    docker logs --tail 20 "$ENGRAM_CONTAINER" >&2 || true
    exit 1
fi

CLIENT_DOMAIN_VALUE="$(get_var CLIENT_DOMAIN)"
HOST_VALUE="$(get_var ENV_PREFIX)$(get_var SUBDOMAIN_ENGRAM).${CLIENT_DOMAIN_VALUE}"
cat <<EOF

Siguiente (los secretos están en $ENV_FILE; no se imprimen aquí):
  1. URL del servicio:   https://${HOST_VALUE}
  2. Token de clientes:  grep '^ENGRAM_CLOUD_TOKEN=' .env
  3. En cada equipo:     engram cloud config --server https://${HOST_VALUE}
                         export ENGRAM_CLOUD_TOKEN=<token>
                         engram cloud enroll <proyecto>
                         engram sync --cloud --project <proyecto>
  4. Proyectos permitidos hoy: $(get_var ENGRAM_CLOUD_ALLOWED_PROJECTS)
     (edita ENGRAM_CLOUD_ALLOWED_PROJECTS en .env y repite 'make install-engram-cloud' para cambiarlos)
  5. Cloudflare: protege este hostname con Access antes de usarlo (ver README).
EOF
