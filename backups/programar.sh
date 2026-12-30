#!/bin/bash
# Programa la copia diaria en el host.
#
#   backups/programar.sh instalar [HH:MM]   (por defecto 03:00)
#   backups/programar.sh quitar
#   backups/programar.sh estado
#
# macOS: LaunchAgent del usuario (si el equipo estaba dormido a esa hora, se ejecuta al despertar).
# Linux: entrada en el crontab del usuario, marcada para poder quitarla o reemplazarla.

set -euo pipefail
INFRA_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$INFRA_DIR/.env"
: "${PLATAFORMA:?falta PLATAFORMA en .env}"
DATA_DIR="${DATA_DIR:-}"
[ -n "$DATA_DIR" ] || DATA_DIR="$(dirname "$INFRA_DIR")/${PLATAFORMA}-data"
LABEL="tech.${PLATAFORMA}.backup"
HORA="${2:-03:00}"
H="${HORA%%:*}"; M="${HORA##*:}"
MARCA="# $LABEL"

case "$(uname -s)-${1:-}" in

Darwin-instalar)
    PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
    mkdir -p "$DATA_DIR/backups/logs" "$(dirname "$PLIST")"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$INFRA_DIR/backups/backup.sh</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key><string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key><integer>$((10#$H))</integer>
        <key>Minute</key><integer>$((10#$M))</integer>
    </dict>
    <key>StandardOutPath</key><string>$DATA_DIR/backups/logs/launchd.log</string>
    <key>StandardErrorPath</key><string>$DATA_DIR/backups/logs/launchd.log</string>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST"
    echo "Instalado $LABEL: copia diaria a las $HORA ($PLIST)"
    ;;

Darwin-quitar)
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
    echo "Quitado $LABEL"
    ;;

Darwin-estado)
    launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -E 'state|last exit code|runs' || echo "$LABEL no está instalado"
    ;;

Linux-instalar)
    mkdir -p "$DATA_DIR/backups/logs"
    linea="$((10#$M)) $((10#$H)) * * * /bin/bash $INFRA_DIR/backups/backup.sh >> $DATA_DIR/backups/logs/cron.log 2>&1 $MARCA"
    { crontab -l 2>/dev/null | grep -vF "$MARCA" || true; echo "$linea"; } | crontab -
    echo "Instalado $LABEL en el crontab de $(id -un): copia diaria a las $HORA"
    ;;

Linux-quitar)
    { crontab -l 2>/dev/null | grep -vF "$MARCA" || true; } | crontab -
    echo "Quitado $LABEL"
    ;;

Linux-estado)
    crontab -l 2>/dev/null | grep -F "$MARCA" || echo "$LABEL no está instalado"
    ;;

*)
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
