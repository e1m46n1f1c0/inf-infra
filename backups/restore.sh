#!/bin/bash
# Restauración de copias de la plataforma.
#
#   backups/restore.sh listar    [--desde local|r2]
#   backups/restore.sh extraer   [--desde local|r2] [--snapshot ID] <directorio>
#   backups/restore.sh verificar [--desde local|r2] [--snapshot ID]
#   backups/restore.sh aplicar   [--desde local|r2] [--snapshot ID]
#
# verificar: restaura en contenedores temporales sin red (misma imagen que producción)
#            y compara filas y documentos con los conteos guardados en la copia. No toca nada.
# aplicar:   SOBRESCRIBE las bases y volúmenes en marcha. Pide confirmación escrita.
#            Detiene antes los contenedores de RESTORE_STOP y los arranca al terminar.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
cargar_config

ACCION="${1:-}"; shift || true
DESDE=local
SNAPSHOT=latest
DESTINO=""
while [ $# -gt 0 ]; do
    case "$1" in
        --desde) DESDE="$2"; shift 2 ;;
        --snapshot) SNAPSHOT="$2"; shift 2 ;;
        *) DESTINO="$1"; shift ;;
    esac
done

restic_desde() {
    case "$DESDE" in
        local) restic_local "$@" ;;
        r2) r2_configurado || die "R2 sin configurar en $SECRETS_DIR/backup.env"; restic_r2 "$@" ;;
        *) die "--desde debe ser local o r2" ;;
    esac
}

# extraer_en <dir>: deja en <dir>/<plataforma>/ el contenido de la instantánea
extraer_en() {
    local dir="$1"
    mkdir -p "$dir"
    log "restic: extrayendo $SNAPSHOT desde $DESDE"
    # </dev/null: restic corre con docker -i y, si no, se comería la confirmación de «aplicar».
    RESTIC_MOUNTS="-v $dir:/restaurar" restic_desde restore "$SNAPSHOT" --host "$PLATAFORMA" --target /restaurar </dev/null
    [ -f "$dir/$PLATAFORMA/manifiesto.txt" ] || die "la instantánea no contiene $PLATAFORMA/manifiesto.txt"
}

esperar() {
    local descripcion="$1"; shift
    local i
    for i in $(seq 1 90); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 2
    done
    die "$descripcion no arrancó a tiempo"
}

# imagen_de <contenedor>: imagen del contenedor en marcha (o la de la copia si no existe)
imagen_de() {
    docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null \
        || awk -v m="$2:" '$1==m {print $3}' "$BASE/manifiesto.txt"
}

hay() { ls "$@" >/dev/null 2>&1; }

case "$ACCION" in

listar)
    restic_desde snapshots --host "$PLATAFORMA"
    ;;

extraer)
    [ -n "$DESTINO" ] || die "indica el directorio de destino"
    extraer_en "$DESTINO"
    log "extraído en $DESTINO/$PLATAFORMA (contiene secretos en config/: bórralo al terminar)"
    ;;

verificar)
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/restore-$PLATAFORMA.XXXXXX")"
    SUF="$(date +%s)"
    MYSQL_TMP="restore-verif-mysql-$SUF"
    PG_TMP="restore-verif-pg-$SUF"
    MONGO_TMP="restore-verif-mongo-$SUF"
    limpiar() {
        docker rm -f "$MYSQL_TMP" "$PG_TMP" "$MONGO_TMP" >/dev/null 2>&1 || true
        rm -rf "$TMP"
    }
    trap limpiar EXIT

    extraer_en "$TMP"
    BASE="$TMP/$PLATAFORMA"
    : > "$TMP/conteos-restaurados.txt"

    if hay "$BASE"/mysql/*.sql.gz; then
        IMG="$(imagen_de "$MYSQL_CONTAINER" mysql)"
        log "verificar: MySQL temporal ($IMG)"
        docker run -d --name "$MYSQL_TMP" --network none \
            -e MYSQL_ROOT_PASSWORD="$(openssl rand -hex 16)" "$IMG" >/dev/null
        # Por TCP solo responde el servidor definitivo (el de inicialización usa --skip-networking).
        esperar "MySQL temporal" docker exec "$MYSQL_TMP" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -h127.0.0.1 -e "SELECT 1"'
        for f in "$BASE"/mysql/*.sql.gz; do
            db="$(basename "$f" .sql.gz)"
            log "verificar: importando mysql $db"
            gunzip -c "$f" | mysql_sql "$MYSQL_TMP" >/dev/null
            conteos_mysql "$MYSQL_TMP" "$db" >> "$TMP/conteos-restaurados.txt"
        done
    fi

    if hay "$BASE"/postgres/*.sql.gz; then
        IMG="$(imagen_de "$POSTGRES_CONTAINER" postgres)"
        log "verificar: Postgres temporal ($IMG)"
        docker run -d --name "$PG_TMP" --network none \
            -e POSTGRES_USER=postgres -e POSTGRES_DB=postgres \
            -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" "$IMG" >/dev/null
        # pg_isready por TCP: el servidor de inicialización solo escucha por socket.
        esperar "Postgres temporal" docker exec "$PG_TMP" sh -c 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
        for f in "$BASE"/postgres/*.sql.gz; do
            db="$(basename "$f" .sql.gz)"
            log "verificar: importando postgres $db"
            docker exec -e DB="$db" "$PG_TMP" sh -c 'createdb -U "$POSTGRES_USER" "$DB"'
            gunzip -c "$f" | pg_sql "$PG_TMP" "$db" >/dev/null
            conteos_pg "$PG_TMP" "$db" >> "$TMP/conteos-restaurados.txt"
        done
    fi

    if hay "$BASE"/mongo/*.archive.gz; then
        IMG="$(imagen_de "$MONGO_CONTAINER" mongo)"
        log "verificar: MongoDB temporal ($IMG)"
        docker run -d --name "$MONGO_TMP" --network none "$IMG" >/dev/null
        esperar "MongoDB temporal" docker exec "$MONGO_TMP" mongosh --quiet --eval 'db.runCommand({ping:1})'
        for f in "$BASE"/mongo/*.archive.gz; do
            db="$(basename "$f" .archive.gz)"
            log "verificar: importando mongo $db"
            docker exec -i "$MONGO_TMP" mongorestore --quiet --archive --gzip < "$f"
            conteos_mongo "$MONGO_TMP" "$db" >> "$TMP/conteos-restaurados.txt"
        done
    fi

    for f in "$BASE"/volumes/*.tar.gz; do
        [ -e "$f" ] || continue
        gzip -t "$f" && tar tzf "$f" >/dev/null && log "verificar: volumen $(basename "$f" .tar.gz) legible"
    done
    for f in $CONFIG_FILES; do
        [ -f "$BASE/config$f" ] || die "falta en la copia el archivo de configuración $f"
    done
    # Claves imprescindibles para usar la copia (p. ej. las de cifrado de Infisical).
    for k in $REQUIRED_CONFIG_KEYS; do
        grep -qh "^$k=." $(for f in $CONFIG_FILES; do printf '%s ' "$BASE/config$f"; done) \
            || die "la copia no contiene $k en su configuración: no se podría usar"
    done

    sort "$TMP/conteos-restaurados.txt" > "$TMP/r.txt"
    sort "$BASE/conteos.txt" > "$TMP/o.txt"
    if diff -u "$TMP/o.txt" "$TMP/r.txt"; then
        log "VERIFICACIÓN OK: $(wc -l < "$TMP/o.txt" | tr -d ' ') tablas/colecciones con los mismos conteos ($(grep '^fecha:' "$BASE/manifiesto.txt"))"
    else
        die "VERIFICACIÓN FALLIDA: los conteos restaurados no coinciden (diff arriba)"
    fi
    ;;

aplicar)
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/restore-$PLATAFORMA.XXXXXX")"
    rearrancar() {
        for c in $RESTORE_STOP; do docker start "$c" >/dev/null 2>&1 || log "aplicar: no se pudo arrancar $c"; done
        rm -rf "$TMP"
    }
    extraer_en "$TMP"
    BASE="$TMP/$PLATAFORMA"
    echo
    cat "$BASE/manifiesto.txt"
    echo
    echo "Esto SOBRESCRIBE las bases y volúmenes en marcha de $PLATAFORMA con la copia anterior."
    [ -n "$RESTORE_STOP" ] && echo "Se detendrán durante la restauración: $RESTORE_STOP"
    printf 'Escribe "RESTAURAR %s" para continuar: ' "$PLATAFORMA"
    read -r confirmacion
    [ "$confirmacion" = "RESTAURAR $PLATAFORMA" ] || { rm -rf "$TMP"; die "cancelado"; }

    trap rearrancar EXIT
    for c in $RESTORE_STOP; do log "aplicar: deteniendo $c"; docker stop "$c" >/dev/null 2>&1 || true; done

    for f in "$BASE"/mysql/*.sql.gz; do
        [ -e "$f" ] || continue
        log "aplicar: mysql $(basename "$f" .sql.gz)"
        gunzip -c "$f" | mysql_sql "$MYSQL_CONTAINER" >/dev/null
    done
    for f in "$BASE"/postgres/*.sql.gz; do
        [ -e "$f" ] || continue
        db="$(basename "$f" .sql.gz)"
        log "aplicar: postgres $db (se borra y se recrea)"
        docker exec -e DB="$db" "$POSTGRES_CONTAINER" sh -c \
            'dropdb -U "$POSTGRES_USER" --if-exists --force "$DB" && createdb -U "$POSTGRES_USER" -O "$POSTGRES_USER" "$DB"'
        gunzip -c "$f" | pg_sql "$POSTGRES_CONTAINER" "$db" >/dev/null
    done
    for f in "$BASE"/mongo/*.archive.gz; do
        [ -e "$f" ] || continue
        db="$(basename "$f" .archive.gz)"
        log "aplicar: mongo $db (--drop)"
        docker exec -i -e DB="$db" "$MONGO_CONTAINER" sh -c '
            if [ -n "${MONGO_INITDB_ROOT_USERNAME:-}" ]; then
                set -- -u "$MONGO_INITDB_ROOT_USERNAME" -p "$MONGO_INITDB_ROOT_PASSWORD" --authenticationDatabase admin
            fi
            exec mongorestore --quiet "$@" --drop --nsInclude "$DB.*" --archive --gzip' < "$f"
    done
    for f in "$BASE"/volumes/*.tar.gz; do
        [ -e "$f" ] || continue
        vol="$(basename "$f" .tar.gz)"
        log "aplicar: volumen $vol (detén antes los contenedores que lo usan o inclúyelos en RESTORE_STOP)"
        docker volume create "$vol" >/dev/null
        docker run --rm -v "$vol:/v" -v "$BASE/volumes:/in:ro" --entrypoint sh "$RESTIC_IMAGE" \
            -c "find /v -mindepth 1 -delete && tar xzf /in/$vol.tar.gz -C /v"
    done
    log "aplicar: terminado. La configuración no se sobrescribe: está en la copia bajo config/ (usa 'extraer')."
    ;;

*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
