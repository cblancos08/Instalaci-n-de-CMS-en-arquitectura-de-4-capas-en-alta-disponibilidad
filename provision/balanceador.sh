#!/bin/bash
# Balanceador de carga Nginx: la única máquina expuesta. Recibe las peticiones
# por HTTPS y las reparte entre los dos servidores web
set -euo pipefail

# Funciones comunes, quitando los saltos de línea de Windows
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
cargar_variables

CERTIFICADO="/etc/ssl/certs/balanceador.crt"
CLAVE="/etc/ssl/private/balanceador.key"

echo "[1/5] Ajustando la resolución de nombres e instalando Nginx"
ajustar_dns
apt-get update -qq
apt-get install -y -qq nginx openssl ufw

echo "[2/5] Generando el certificado autofirmado"
if [[ ! -f "$CERTIFICADO" || ! -f "$CLAVE" ]]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days "$SSL_DAYS" \
    -utf8 -subj "$SSL_SUBJECT" \
    -addext "subjectAltName=$SSL_SAN" \
    -keyout "$CLAVE" -out "$CERTIFICADO"
fi
# La clave privada solo la puede leer root
chmod 600 "$CLAVE"
chmod 644 "$CERTIFICADO"

echo "[3/5] Configurando el balanceo"
cat > /etc/nginx/conf.d/seguridad.conf <<'EOF'
# No muestra la versión de Nginx en las cabeceras ni en las páginas de error
server_tokens off;
EOF
cat > /etc/nginx/conf.d/balanceo.conf <<'EOF'
# Formato del log del balanceador: a qué servidor web se envía cada petición
# (su IP y el nombre que devuelve en la cabecera X-Servidor)
log_format balanceo '$remote_addr [$time_local] "$request" $status '
                    'servidor=$upstream_addr ($upstream_http_x_servidor) '
                    'tiempo=$upstream_response_time';
EOF
# Las comillas de 'EOF' evitan que Bash sustituya las variables propias de Nginx
cat > /etc/nginx/sites-available/balanceador <<'EOF'
# Grupo de servidores web. Por defecto reparte por turnos (round robin).
# Tras 3 fallos, un servidor se aparta durante 10 segundos
upstream servidores_web {
    server __IP_WEB1__:80 max_fails=3 fail_timeout=10s;
    server __IP_WEB2__:80 max_fails=3 fail_timeout=10s;
}

# Todo lo que llega por HTTP se redirige a HTTPS
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name localhost;

    access_log /var/log/nginx/access.log balanceo;

    # La redirección apunta al puerto del anfitrión (8443), no al 443
    return 301 __WP_URL__$request_uri;
}

server {
    # HTTPS con HTTP/2
    listen 443 ssl http2 default_server;
    listen [::]:443 ssl http2 default_server;
    server_name localhost;

    ssl_certificate __CERTIFICADO__;
    ssl_certificate_key __CLAVE__;
    ssl_protocols TLSv1.2 TLSv1.3;

    access_log /var/log/nginx/access.log balanceo;

    # Tamaño máximo de las peticiones, para poder subir ficheros grandes
    client_max_body_size __POST_MAX_SIZE__;

    # Cabeceras de seguridad para el navegador
    add_header X-Frame-Options SAMEORIGIN always;
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    location / {
        proxy_pass http://servidores_web;
        # Nombre pedido con su puerto (localhost:8443)
        proxy_set_header Host $http_host;
        # IP real del visitante y protocolo con el que ha entrado
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        # Si un servidor web no responde en 2 segundos, se prueba con el otro
        proxy_connect_timeout 2s;
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }
}
EOF
sed -i -e "s|__IP_WEB1__|${IP_WEB1}|g" \
  -e "s|__IP_WEB2__|${IP_WEB2}|g" \
  -e "s|__WP_URL__|${WP_URL}|g" \
  -e "s|__CERTIFICADO__|${CERTIFICADO}|g" \
  -e "s|__CLAVE__|${CLAVE}|g" \
  -e "s|__POST_MAX_SIZE__|${POST_MAX_SIZE}|g" \
  /etc/nginx/sites-available/balanceador
# Se activa el sitio del balanceador y se desactiva el de por defecto
ln -sf /etc/nginx/sites-available/balanceador /etc/nginx/sites-enabled/balanceador
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl restart nginx

echo "[4/5] Configurando el cortafuegos"
preparar_cortafuegos
# Puertos web abiertos: llegan a través de los puertos mapeados por Vagrant
ufw allow 80/tcp comment "HTTP"
ufw allow 443/tcp comment "HTTPS"
activar_cortafuegos

echo "[5/5] Comprobando el balanceo"
systemctl is-active nginx
# Cuatro peticiones seguidas: se alternan los dos servidores web
for i in 1 2 3 4; do
  curl -skI -H "Host: localhost:8443" https://127.0.0.1/ | grep -i "^x-servidor" || true
done
echo "Balanceador preparado: WordPress en ${WP_URL}"
