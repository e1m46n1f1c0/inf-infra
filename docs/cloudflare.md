# Cloudflare de la plataforma

Lo que hay que crear en Cloudflare para una plataforma. Hasta que esto viva en código (OpenTofu o un script contra la API), es un paso manual del procedimiento: **copia esta tabla en el repositorio de la plataforma y rellénala con los valores reales**, para poder rehacerlo igual en otra cuenta o tras un desastre.

## 1. Túnel

Zero Trust → Networks → Tunnels → Create a tunnel (tipo Cloudflared).

| Campo | Valor |
| :--- | :--- |
| Nombre | `<plataforma>` (un túnel por plataforma y servidor) |
| Token | En `.env` como `TUNNEL_TOKEN` (fuente: Infisical). Nunca en el repositorio. |

## 2. Rutas (Public hostnames)

Todas al Traefik de la plataforma por **HTTP**: Cloudflare termina el TLS público.

| Hostname | Servicio |
| :--- | :--- |
| `ejemplo.com` | `http://<plataforma>-traefik:80` |
| `*.ejemplo.com` | `http://<plataforma>-traefik:80` |

- Al guardar una ruta, Cloudflare crea el registro DNS (CNAME al túnel). Un registro concreto tiene prioridad sobre el comodín: así se sirve un subdominio desde otra plataforma.
- **Trampa:** borrar todas las rutas de un túnel en el panel borra también sus registros DNS.
- Un túnel reparte el tráfico entre **todas** sus réplicas: no arranques un segundo conector con el mismo token en otra red, porque Traefik solo confía en `EDGE_CLOUDFLARED_IP`.

## 3. DNS adicional

Correo y verificaciones que no pasan por el túnel (MX, SPF, DKIM, DMARC…):

| Tipo | Nombre | Contenido | Proxy |
| :--- | :--- | :--- | :--- |
| | | | |

## 4. Access (opcional)

Zero Trust → Access → Applications, para herramientas internas (bases de datos, colas, paneles).

| Aplicación | Hostname | Política |
| :--- | :--- | :--- |
| | | |
