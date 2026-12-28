#!/usr/bin/env bash
# Gestiona usuarios de MySQL del stack con contraseñas seguras generadas.
#
# Uso:
#   scripts/mysql-usuario.sh crear <usuario> <base>[,<base>...] [--env ARCHIVO [--prefijo PREFIJO]]
#   scripts/mysql-usuario.sh rotar <usuario> [--env ARCHIVO [--prefijo PREFIJO]]
#   scripts/mysql-usuario.sh listar
#   scripts/mysql-usuario.sh eliminar <usuario>
#   scripts/mysql-usuario.sh rotar-root
#
# crear:  crea el usuario (host '%') con todos los permisos solo sobre esas bases
#         (las crea si no existen) y devuelve usuario y contraseña.
# rotar:  genera una contraseña nueva para un usuario existente.
# --env:  en vez de mostrar la contraseña, la escribe en ese archivo como
#         <PREFIJO>_USERNAME y <PREFIJO>_PASSWORD (por defecto DB_DEFAULT, el
#         formato de los .infinyti). Crea las líneas que falten.
# rotar-root: contraseña nueva para root (todas sus entradas) y la guarda en
#         DB_ROOT_PASSWORD del .env. Después hay que recrear mysql y dbgate para
#         que su entorno la recoja: docker compose up -d mysql dbgate
#
# La contraseña de root se lee siempre de DB_ROOT_PASSWORD en el .env del stack.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_STACK="$PROJECT_DIR/.env"
PROJECT="$(grep -E '^COMPOSE_PROJECT_NAME=' "$ENV_STACK" | tail -1 | cut -d= -f2- | tr -d '"'"'")"
CONTAINER="${MYSQL_CONTAINER:-${PROJECT}-mysql}"

die() { echo "Error: $*" >&2; exit 1; }

valor_env() { grep -E "^$1=" "$2" | tail -1 | cut -d= -f2- | tr -d '"'"'" || true; }

generar_clave() {
  # 32 caracteres alfanuméricos: sin símbolos que rompan .env, URLs o comillas.
  local c=""
  while [ "${#c}" -lt 32 ]; do
    c="$c$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${c:0:32}"
}

nombre_valido() {
  [[ "$1" =~ ^[A-Za-z0-9_]{1,32}$ ]] || die "nombre no válido: '$1' (solo letras, números y _; máx. 32)"
}

# Ejecuta SQL (por stdin) como root, con la contraseña del .env.
sql_root() {
  MYSQL_PWD="$(valor_env DB_ROOT_PASSWORD "$ENV_STACK")" \
    docker exec -i -e MYSQL_PWD "$CONTAINER" mysql -uroot -N "$@"
}

existe_usuario() {
  [ "$(echo "SELECT COUNT(*) FROM mysql.user WHERE user='$1';" | sql_root)" != "0" ]
}

# Escribe CLAVE=VALOR en un archivo: sustituye la línea si existe o la añade.
escribir_env() {
  local archivo="$1" clave="$2" valor="$3"
  if grep -qE "^$clave=" "$archivo"; then
    CLAVE="$clave" VALOR="$valor" python3 -I -c '
import os, re, sys
p = sys.argv[1]; k = os.environ["CLAVE"]; v = os.environ["VALOR"]
s = open(p).read()
s = re.sub(r"(?m)^" + re.escape(k) + r"=.*$", lambda m: k + "=" + v, s)
open(p, "w").write(s)' "$archivo"
  else
    printf '\n%s=%s\n' "$clave" "$valor" >> "$archivo"
  fi
}

entregar() {
  local usuario="$1" clave="$2" archivo="$3" prefijo="$4"
  if [ -n "$archivo" ]; then
    escribir_env "$archivo" "${prefijo}_USERNAME" "$usuario"
    escribir_env "$archivo" "${prefijo}_PASSWORD" "$clave"
    chmod 600 "$archivo"
    echo "Usuario:    $usuario"
    echo "Contraseña: escrita en $archivo (${prefijo}_PASSWORD, ${#clave} caracteres)"
  else
    echo "Usuario:    $usuario"
    echo "Contraseña: $clave"
    echo "Host:       ${CONTAINER} (puerto 3306, red del stack)"
    echo "Guárdala ahora: no se vuelve a mostrar."
  fi
}

leer_opciones() {
  ARCHIVO=""; PREFIJO="DB_DEFAULT"
  while [ $# -gt 0 ]; do
    case "$1" in
      --env) ARCHIVO="${2:-}"; shift 2 ;;
      --prefijo) PREFIJO="${2:-}"; shift 2 ;;
      *) die "opción desconocida: $1" ;;
    esac
  done
  if [ -n "$ARCHIVO" ] && [ ! -f "$ARCHIVO" ]; then die "no existe $ARCHIVO"; fi
  [[ "$PREFIJO" =~ ^[A-Z0-9_]+$ ]] || die "prefijo no válido: $PREFIJO"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  crear)
    usuario="${1:-}"; bases="${2:-}"; shift 2 2>/dev/null || die "uso: crear <usuario> <base>[,<base>...]"
    nombre_valido "$usuario"
    leer_opciones "$@"
    existe_usuario "$usuario" && die "el usuario '$usuario' ya existe (usa: rotar $usuario)"
    clave="$(generar_clave)"
    {
      echo "CREATE USER '$usuario'@'%' IDENTIFIED BY '$clave';"
      IFS=',' read -ra lista <<< "$bases"
      for b in "${lista[@]}"; do
        nombre_valido "$b"
        echo "CREATE DATABASE IF NOT EXISTS \`$b\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
        echo "GRANT ALL PRIVILEGES ON \`$b\`.* TO '$usuario'@'%';"
      done
      echo "FLUSH PRIVILEGES;"
    } | sql_root
    echo "Creado '$usuario' con permisos sobre: $bases"
    entregar "$usuario" "$clave" "$ARCHIVO" "$PREFIJO"
    ;;
  rotar)
    usuario="${1:-}"; shift || die "uso: rotar <usuario>"
    nombre_valido "$usuario"
    [ "$usuario" = "root" ] && die "para root usa: rotar-root"
    leer_opciones "$@"
    existe_usuario "$usuario" || die "no existe el usuario '$usuario'"
    clave="$(generar_clave)"
    echo "SELECT CONCAT('ALTER USER \'', user, '\'@\'', host, '\' IDENTIFIED BY \'$clave\';') FROM mysql.user WHERE user='$usuario';" \
      | sql_root | sql_root
    echo "Contraseña de '$usuario' rotada."
    entregar "$usuario" "$clave" "$ARCHIVO" "$PREFIJO"
    ;;
  listar)
    echo "SELECT user, host FROM mysql.user WHERE user NOT LIKE 'mysql.%' ORDER BY user;" | sql_root | while read -r u h; do
      permisos="$(echo "SELECT GROUP_CONCAT(DISTINCT db ORDER BY db) FROM mysql.db WHERE user='$u' AND host='$h';" | sql_root)"
      [ "$u" = "root" ] && permisos="(todas)"
      printf '%-22s %-10s %s\n' "$u" "$h" "${permisos/NULL/-}"
    done
    ;;
  eliminar)
    usuario="${1:-}"; nombre_valido "$usuario"
    [ "$usuario" = "root" ] && die "no se elimina root"
    existe_usuario "$usuario" || die "no existe el usuario '$usuario'"
    read -r -p "Escribe ELIMINAR $usuario para confirmar: " conf
    [ "$conf" = "ELIMINAR $usuario" ] || die "cancelado"
    echo "SELECT CONCAT('DROP USER \'', user, '\'@\'', host, '\';') FROM mysql.user WHERE user='$usuario';" | sql_root | sql_root
    echo "Eliminado '$usuario' (las bases no se tocan)."
    ;;
  rotar-root)
    clave="$(generar_clave)"
    echo "SELECT CONCAT('ALTER USER \'root\'@\'', host, '\' IDENTIFIED BY \'$clave\';') FROM mysql.user WHERE user='root';" \
      | sql_root | sql_root
    escribir_env "$ENV_STACK" DB_ROOT_PASSWORD "$clave"
    chmod 600 "$ENV_STACK"
    echo "Contraseña de root rotada (${#clave} caracteres) y guardada en DB_ROOT_PASSWORD de .env."
    echo "Recrea mysql y dbgate para que su entorno la recoja: docker compose up -d mysql dbgate"
    ;;
  *)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
