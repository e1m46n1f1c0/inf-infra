#!/bin/bash
# Funciones comunes de backup.sh y restore.sh (bash 3.2 de macOS y Linux).
# No ejecutar directamente: se carga con `source`.
#
# Mismo módulo en la plantilla de plataforma y en la de ops: lo que cambia es el .env.

set -euo pipefail
umask 077

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log()  { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die()  { log "ERROR: $*" >&2; exit 1; }

# --- Configuración -----------------------------------------------------------

cargar_config() {
    [ -f "$INFRA_DIR/.env" ] || die "falta $INFRA_DIR/.env (ejecuta scripts/instalar.sh)"
    # shellcheck disable=SC1091
    . "$INFRA_DIR/.env"

    : "${PLATAFORMA:?falta PLATAFORMA en .env}"
    DATA_DIR="${DATA_DIR:-}"
    [ -n "$DATA_DIR" ] || DATA_DIR="$(dirname "$INFRA_DIR")/${PLATAFORMA}-data"
    RESTIC_IMAGE="${RESTIC_IMAGE:-restic/restic:0.20.0}"
    MYSQL_CONTAINER="${MYSQL_CONTAINER:-${PLATAFORMA}-mysql}"
    MYSQL_DATABASES="${MYSQL_DATABASES:-}"
    POSTGRES_CONTAINER="${POSTGRES_CONTAINER:-${PLATAFORMA}-postgres}"
    POSTGRES_DATABASES="${POSTGRES_DATABASES:-}"
    MONGO_CONTAINER="${MONGO_CONTAINER:-${PLATAFORMA}-mongodb}"
    MONGO_DATABASES="${MONGO_DATABASES:-}"
    VOLUMES="${VOLUMES:-}"
    CONFIG_FILES="${CONFIG_FILES:-}"
    [ -n "$CONFIG_FILES" ] || CONFIG_FILES="$INFRA_DIR/.env"
    RESTORE_STOP="${RESTORE_STOP:-}"
    REQUIRED_CONFIG_KEYS="${REQUIRED_CONFIG_KEYS:-}"
    KEEP_DAILY="${KEEP_DAILY:-7}"
    KEEP_WEEKLY="${KEEP_WEEKLY:-4}"
    KEEP_MONTHLY="${KEEP_MONTHLY:-6}"
    CHECK_WEEKDAY="${CHECK_WEEKDAY:-7}"

    BACKUP_DIR="$DATA_DIR/backups"
    LOCAL_REPO="$BACKUP_DIR/restic"
    STAGING="$BACKUP_DIR/staging"
    LOG_DIR="$BACKUP_DIR/logs"
    SECRETS_DIR="$DATA_DIR/secrets"
    PASSWORD_FILE="$SECRETS_DIR/restic-password"

    # Secretos (R2 y avisos) fuera del repositorio. alertas.env es el del host (ops).
    R2_ACCOUNT_ID="" R2_BUCKET="" R2_ACCESS_KEY_ID="" R2_SECRET_ACCESS_KEY=""
    TELEGRAM_BOT_TOKEN="" TELEGRAM_CHAT_ID="" DISCORD_WEBHOOK_URL="" HEALTHCHECK_URL=""
    for f in "$SECRETS_DIR/alertas.env" "$SECRETS_DIR/backup.env"; do
        # shellcheck disable=SC1090
        [ -f "$f" ] && . "$f"
    done

    mkdir -p "$LOCAL_REPO" "$LOG_DIR" "$SECRETS_DIR"
    [ -s "$PASSWORD_FILE" ] || die "falta la contraseña de restic en $PASSWORD_FILE (scripts/instalar.sh la genera)"
}

r2_configurado() {
    [ -n "$R2_ACCOUNT_ID" ] && [ -n "$R2_BUCKET" ] && [ -n "$R2_ACCESS_KEY_ID" ] && [ -n "$R2_SECRET_ACCESS_KEY" ]
}

r2_repo() { printf 's3:https://%s.r2.cloudflarestorage.com/%s/%s' "$R2_ACCOUNT_ID" "$R2_BUCKET" "$PLATAFORMA"; }

# --- restic en contenedor ----------------------------------------------------
# restic_local <args>   → repositorio local (montado en /repo)
# restic_r2 <args>      → repositorio en Cloudflare R2
# Montajes extra: variable RESTIC_MOUNTS con opciones "-v origen:destino".

restic_local() {
    # shellcheck disable=SC2086
    docker run --rm -i \
        -e RESTIC_REPOSITORY=/repo \
        -e RESTIC_PASSWORD_FILE=/run/restic-password \
        -v "$PASSWORD_FILE:/run/restic-password:ro" \
        -v "$LOCAL_REPO:/repo" \
        ${RESTIC_MOUNTS:-} \
        "$RESTIC_IMAGE" "$@"
}

restic_r2() {
    # shellcheck disable=SC2086
    docker run --rm -i \
        -e RESTIC_REPOSITORY="$(r2_repo)" \
        -e RESTIC_PASSWORD_FILE=/run/restic-password \
        -e AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
        -e AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
        -e RESTIC_FROM_REPOSITORY=/repo \
        -e RESTIC_FROM_PASSWORD_FILE=/run/restic-password \
        -v "$PASSWORD_FILE:/run/restic-password:ro" \
        -v "$LOCAL_REPO:/repo" \
        ${RESTIC_MOUNTS:-} \
        "$RESTIC_IMAGE" -o s3.region=auto "$@"
}

# --- Bases de datos (docker exec con las credenciales del propio contenedor) ---

contenedor_activo() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" = "true" ]
}

# mysql_sql <contenedor>  (SQL por stdin, salida en bruto sin cabeceras)
mysql_sql() {
    docker exec -i "$1" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot -N -B'
}

# pg_sql <contenedor> [base]  (SQL por stdin, salida en bruto, se detiene al primer error)
pg_sql() {
    docker exec -i -e DB="${2:-}" "$1" sh -c 'exec psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${DB:-$POSTGRES_DB}" -tA'
}

# mongo_js <contenedor> <js>
mongo_js() {
    docker exec -e JS="$2" "$1" sh -c '
        if [ -n "${MONGO_INITDB_ROOT_USERNAME:-}" ]; then
            set -- -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin
        fi
        exec mongosh --quiet "$@" --eval "$JS"'
}

# Recuento exacto de filas por tabla: "mysql <base>.<tabla> <n>"
conteos_mysql() {
    local c="$1" db="$2" consulta
    consulta="$(printf "SELECT CONCAT('SELECT ''', table_schema, '.', table_name, ''', COUNT(*) FROM \`', table_schema, '\`.\`', table_name, '\`') FROM information_schema.tables WHERE table_schema = '%s' AND table_type = 'BASE TABLE' ORDER BY table_name;\n" "$db" | mysql_sql "$c" | awk 'NR>1{printf " UNION ALL "} {printf "%s", $0} END{if (NR) print ";"}')"
    [ -n "$consulta" ] || return 0
    printf '%s\n' "$consulta" | mysql_sql "$c" | awk '{print "mysql " $1 " " $2}' | sort
}

# Recuento exacto de filas por tabla: "pg <base>.<esquema>.<tabla> <n>"
conteos_pg() {
    local c="$1" db="$2" consulta
    consulta="$(pg_sql "$c" "$db" <<SQL | awk 'NR>1{printf " UNION ALL "} {printf "%s", $0} END{if (NR) print ";"}'
SELECT format('SELECT %L, count(*) FROM %I.%I', '$db.' || table_schema || '.' || table_name, table_schema, table_name)
FROM information_schema.tables
WHERE table_type = 'BASE TABLE' AND table_schema NOT IN ('pg_catalog', 'information_schema')
ORDER BY table_schema, table_name;
SQL
)"
    [ -n "$consulta" ] || return 0
    printf '%s\n' "$consulta" | pg_sql "$c" "$db" | awk -F'|' '{print "pg " $1 " " $2}' | sort
}

# Recuento de documentos por colección: "mongo <base>.<colección> <n>"
conteos_mongo() {
    local c="$1" db="$2"
    mongo_js "$c" "const d=db.getSiblingDB('$db'); d.getCollectionNames().sort().forEach(n => print('mongo $db.' + n + ' ' + d.getCollection(n).countDocuments({})))" | sort
}

# --- Avisos ------------------------------------------------------------------

# JSON de un mensaje de Discord (sin jq): recorta a 1900 caracteres y escapa \, ", saltos y tabuladores.
discord_json() {
    local t="${1:0:1900}"
    t="${t//\\/\\\\}"; t="${t//\"/\\\"}"
    t="${t//$'\r'/}"; t="${t//$'\n'/\\n}"; t="${t//$'\t'/\\t}"
    printf '{"content":"%s"}' "$t"
}

avisar() {
    local texto="$1"
    if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
        curl -fsS --max-time 15 -o /dev/null \
            --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
            --data-urlencode "text=$texto" \
            "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage" || log "aviso: no se pudo enviar a Telegram"
    fi
    if [ -n "$DISCORD_WEBHOOK_URL" ]; then
        curl -fsS --max-time 15 --retry 2 -o /dev/null -H 'Content-Type: application/json' \
            --data "$(discord_json "$texto")" "$DISCORD_WEBHOOK_URL" || log "aviso: no se pudo enviar a Discord"
    fi
}

ping_healthcheck() {
    local sufijo="${1:-}"
    [ -n "$HEALTHCHECK_URL" ] || return 0
    curl -fsS --max-time 15 -o /dev/null "$HEALTHCHECK_URL$sufijo" || log "aviso: no se pudo avisar a healthcheck"
}
