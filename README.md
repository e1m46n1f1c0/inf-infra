# Plantilla de plataforma

Repositorio base desde el que se crea la infraestructura de cada plataforma (un dominio o grupo de apps): **borde propio** (túnel de Cloudflare + Traefik + socket-proxy), **motores de datos** y **copias de seguridad**. Funciona igual en macOS (OrbStack) y en Linux (Docker Engine).

Principio: **reproducible desde cero en cualquier servidor sin adaptar nada**. Entre servidores solo cambian los datos (`.env`, tokens); si algo hay que cambiar a mano en un servidor, es un fallo de este repositorio y se corrige aquí.

```
Cloudflare (TLS público, DNS, Access)
   │  túnel de la plataforma
   ▼
<p>-cloudflared ──HTTP──▶ <p>-traefik ──▶ apps (etiqueta traefik.tier=<tier>)
  <p>_edge (IP fija)        │ lee Docker solo vía <p>-socket-proxy (lectura)
                            └─ private-network-<p>
apps ──▶ <p>-mysql · <p>-postgres · <p>-mongodb · <p>-redis   (<p>_data, interna)
```

## Crear una plataforma nueva

1. Crea el repositorio de la plataforma desde esta plantilla (en GitHub, *Use this template*; o clona y cambia `origin`). Conserva esta plantilla como remoto `base` para recibir mejoras:
   ```bash
   git remote add base git@github.com:e1m46n1f1c0/inf-infra.git
   git fetch base && git merge base/main
   ```
2. En el servidor, con Docker instalado (lo prepara `ops-infra`):
   ```bash
   scripts/instalar.sh          # crea .env (600), genera contraseñas y la de restic
   # edita .env: PLATAFORMA, TRAEFIK_TIER, COMPOSE_PROFILES, EDGE_SUBNET y sus IP
   scripts/instalar.sh          # otra vez: valida y comprueba la subred
   ```
3. Cloudflare: túnel, rutas y DNS según [docs/cloudflare.md](docs/cloudflare.md); pon el token en `TUNNEL_TOKEN`.
4. Si hay datos: `backups/restore.sh aplicar --desde r2`.
5. `docker compose up -d` y `backups/programar.sh instalar`.

Los secretos salen de Infisical (proyecto de la plataforma + entorno `dev`, `alpha`, `beta` o `prod`); `.env` nunca entra en git.

## Varias plataformas en un servidor

Cada una con su repositorio, su túnel y una subred de borde distinta (`EDGE_SUBNET`: `172.31.253.0/29`, `.8/29`, `.16/29`…). `scripts/instalar.sh` avisa si choca. No comparten redes, motores ni Traefik.

## Contrato con las apps

Las apps viven en sus propios repositorios y se enganchan así:

```yaml
services:
  app:
    image: alvalab/infinyti:8.5-alpine        # o la imagen de la app, publicada para amd64 y arm64
    networks: [proxy, data]
    labels:
      - traefik.enable=true
      - traefik.tier=<TRAEFIK_TIER>
      - traefik.http.routers.<nombre>.rule=Host(`app.ejemplo.com`)
      - traefik.http.routers.<nombre>.entrypoints=web
      - traefik.http.routers.<nombre>.tls=false
networks:
  proxy: { external: true, name: private-network-<PLATAFORMA> }
  data:  { external: true, name: <PLATAFORMA>_data }
```

- **HTTP interno:** un router con `tls=true` no responde por HTTP. El HTTPS lo pone Cloudflare.
- Las apps conectan a los motores por su nombre de contenedor (`<PLATAFORMA>-mysql`, …) con usuarios propios, no con root.
- Entornos (`dev`, `beta`, `prod`) en la misma plataforma: prefijo de subdominio (`beta-login`) y bases y usuarios separados.
- Sin compilar en el servidor: las imágenes se construyen en CI para `linux/amd64` y `linux/arm64`.

## Servicios propios de una plataforma

Lo que no es común (colas, buzones de prueba, almacenamiento S3…) va en `docker-compose.override.yml` del repositorio de la plataforma, que compose carga solo. Así este `docker-compose.yml` se mantiene igual que la plantilla y las mejoras llegan con un `merge`.

## Copias de seguridad

`backups/backup.sh` hace volcados lógicos (MySQL, Postgres, MongoDB), copia volúmenes y archivos de configuración, y lo guarda con restic en `$DATA_DIR/backups/restic`; si `$DATA_DIR/secrets/backup.env` tiene credenciales de Cloudflare R2, copia también allí. Qué se copia: variables `*_DATABASES`, `VOLUMES` y `CONFIG_FILES` de `.env`.

| Comando | Qué hace |
| :--- | :--- |
| `backups/backup.sh [--check]` | Copia (y verificación de integridad; automática el día `CHECK_WEEKDAY`) |
| `backups/restore.sh listar [--desde r2]` | Instantáneas |
| `backups/restore.sh verificar` | Restaura en contenedores temporales sin red y compara conteos. No toca nada |
| `backups/restore.sh aplicar` | Sobrescribe las bases en marcha (pide confirmación escrita) |
| `backups/programar.sh instalar [HH:MM]` | Copia diaria: LaunchAgent en macOS, crontab en Linux |

**La contraseña de restic (`$DATA_DIR/secrets/restic-password`) debe guardarse fuera del servidor**: sin ella las copias no se pueden leer.

## Versiones

Todas las imágenes van fijadas por versión y digest. Para actualizar una, cambia ambos en `docker-compose.yml` de esta plantilla y fusiona en las plataformas.
