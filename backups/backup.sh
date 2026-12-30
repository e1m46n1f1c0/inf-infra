#!/bin/bash
# Copia de seguridad de la plataforma (bases, volúmenes y configuración) con restic.
#
#   backups/backup.sh            copia completa: local + Cloudflare R2 (si está configurado)
#   backups/backup.sh --check    además verifica la integridad de los repositorios
#
# Flujo: volcados lógicos → staging → restic (repositorio local) → restic copy a R2 → retención.
# El staging contiene secretos en claro y se borra siempre al terminar.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
cargar_config

HACER_CHECK=0
[ "${1:-}" = "--check" ] && HACER_CHECK=1
[ "$(date +%u)" = "$CHECK_WEEKDAY" ] && HACER_CHECK=1

LOG_FILE="$LOG_DIR/backup-$(date +%Y%m%d).log"
exec > >(tee -a "$LOG_FILE") 2>&1

LOCK="$BACKUP_DIR/.lock"
mkdir "$LOCK" 2>/dev/null || die "ya hay una copia en marcha ($LOCK)"

terminar() {
    local estado=$?
    rm -rf "$STAGING" "$LOCK"
    if [ "$estado" -ne 0 ]; then
        log "copia FALLIDA (código $estado). Log: $LOG_FILE"
        avisar "❌ Copia de $PLATAFORMA fallida en $(hostname -s) (código $estado). Log: $LOG_FILE"
        ping_healthcheck /fail
    fi
    find "$LOG_DIR" -name 'backup-*.log' -mtime +30 -delete 2>/dev/null || true
}
trap terminar EXIT

log "=== copia de $PLATAFORMA ==="
ping_healthcheck /start

rm -rf "$STAGING"
mkdir -p "$STAGING/mysql" "$STAGING/postgres" "$STAGING/mongo" "$STAGING/volumes" "$STAGING/config"
: > "$STAGING/conteos.txt"

# --- MySQL --------------------------------------------------------------------
if [ -n "$MYSQL_DATABASES" ]; then
    contenedor_activo "$MYSQL_CONTAINER" || die "MySQL ($MYSQL_CONTAINER) no está en marcha"
    for db in $MYSQL_DATABASES; do
        log "mysql: volcando $db"
        docker exec -e DB="$db" "$MYSQL_CONTAINER" sh -c \
            'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysqldump -uroot --single-transaction --quick --routines --triggers --events --no-tablespaces --set-gtid-purged=OFF --databases "$DB"' \
            | gzip -6 > "$STAGING/mysql/$db.sql.gz"
        gzip -t "$STAGING/mysql/$db.sql.gz"
        conteos_mysql "$MYSQL_CONTAINER" "$db" >> "$STAGING/conteos.txt"
    done
fi

# --- Postgres -------------------------------------------------------------------
if [ -n "$POSTGRES_DATABASES" ]; then
    contenedor_activo "$POSTGRES_CONTAINER" || die "Postgres ($POSTGRES_CONTAINER) no está en marcha"
    for db in $POSTGRES_DATABASES; do
        log "postgres: volcando $db"
        docker exec -e DB="$db" "$POSTGRES_CONTAINER" sh -c \
            'exec pg_dump -U "$POSTGRES_USER" -d "$DB" --no-owner --no-privileges' \
            | gzip -6 > "$STAGING/postgres/$db.sql.gz"
        gzip -t "$STAGING/postgres/$db.sql.gz"
        conteos_pg "$POSTGRES_CONTAINER" "$db" >> "$STAGING/conteos.txt"
    done
fi

# --- MongoDB ------------------------------------------------------------------
if [ -n "$MONGO_DATABASES" ]; then
    contenedor_activo "$MONGO_CONTAINER" || die "MongoDB ($MONGO_CONTAINER) no está en marcha"
    for db in $MONGO_DATABASES; do
        log "mongo: volcando $db"
        docker exec -e DB="$db" "$MONGO_CONTAINER" sh -c '
            if [ -n "${MONGO_INITDB_ROOT_USERNAME:-}" ]; then
                set -- -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin
            fi
            exec mongodump --quiet "$@" --db "$DB" --archive --gzip' \
            > "$STAGING/mongo/$db.archive.gz"
        [ -s "$STAGING/mongo/$db.archive.gz" ] || die "el volcado de mongo $db está vacío"
        conteos_mongo "$MONGO_CONTAINER" "$db" >> "$STAGING/conteos.txt"
    done
fi

# --- Volúmenes Docker ----------------------------------------------------------
for vol in $VOLUMES; do
    docker volume inspect "$vol" >/dev/null 2>&1 || die "no existe el volumen $vol"
    log "volumen: $vol"
    docker run --rm -v "$vol:/v:ro" -v "$STAGING/volumes:/out" --entrypoint tar "$RESTIC_IMAGE" \
        czf "/out/$vol.tar.gz" -C /v .
done

# --- Configuración con secretos (hasta que viva en Infisical) ------------------
for f in $CONFIG_FILES; do
    [ -f "$f" ] || die "no existe el archivo de configuración $f"
    destino="$STAGING/config${f}"
    mkdir -p "$(dirname "$destino")"
    cp -p "$f" "$destino"
done

{
    echo "plataforma: $PLATAFORMA"
    echo "fecha: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "host: $(hostname -s)"
    [ -n "$MYSQL_DATABASES" ] && echo "mysql: $MYSQL_CONTAINER $(docker inspect -f '{{.Config.Image}}' "$MYSQL_CONTAINER") [$MYSQL_DATABASES]"
    [ -n "$POSTGRES_DATABASES" ] && echo "postgres: $POSTGRES_CONTAINER $(docker inspect -f '{{.Config.Image}}' "$POSTGRES_CONTAINER") [$POSTGRES_DATABASES]"
    [ -n "$MONGO_DATABASES" ] && echo "mongo: $MONGO_CONTAINER $(docker inspect -f '{{.Config.Image}}' "$MONGO_CONTAINER") [$MONGO_DATABASES]"
    echo "volumes: $VOLUMES"
    echo "config: $CONFIG_FILES"
} > "$STAGING/manifiesto.txt"
log "staging: $(du -sh "$STAGING" | cut -f1), $(wc -l < "$STAGING/conteos.txt" | tr -d ' ') tablas/colecciones contadas"

# --- Repositorio local ----------------------------------------------------------
if [ ! -f "$LOCAL_REPO/config" ]; then
    log "restic: inicializando repositorio local"
    restic_local init
fi
log "restic: copia en el repositorio local"
RESTIC_MOUNTS="-v $STAGING:/$PLATAFORMA:ro" restic_local backup --host "$PLATAFORMA" --tag diaria "/$PLATAFORMA"
restic_local forget --host "$PLATAFORMA" --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" --prune
[ "$HACER_CHECK" = 1 ] && { log "restic: verificando repositorio local"; restic_local check --read-data-subset=10%; }

# --- Cloudflare R2 ------------------------------------------------------------------
if r2_configurado; then
    if ! restic_r2 cat config >/dev/null 2>&1; then
        log "restic: inicializando repositorio en R2"
        restic_r2 init --copy-chunker-params --from-repo /repo
    fi
    log "restic: copiando instantáneas a R2"
    restic_r2 copy --from-repo /repo
    restic_r2 forget --host "$PLATAFORMA" --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" --prune
    [ "$HACER_CHECK" = 1 ] && { log "restic: verificando R2"; restic_r2 check --read-data-subset=5%; }
else
    log "AVISO: R2 sin configurar ($SECRETS_DIR/backup.env): la copia solo está en este equipo"
fi

log "=== copia de $PLATAFORMA terminada ==="
ping_healthcheck
