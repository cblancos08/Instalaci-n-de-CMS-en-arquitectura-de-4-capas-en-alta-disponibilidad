#!/bin/bash
# Servidor web Nginx. El mismo script sirve para los dos servidores web:
# montan WordPress por NFS y envían el PHP a PHP-FPM en serverNFS
set -euo pipefail

# Funciones comunes, quitando los saltos de línea de Windows
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
cargar_variables

echo "[1/6] Ajustando la resolución de nombres e instalando Nginx y el cliente NFS"
ajustar_dns
apt-get update -qq
apt-get install -y -qq nginx nfs-common curl ufw

echo "[2/6] Montando la carpeta de WordPress por NFS"
mkdir -p "$WP_PATH"
# Se borra la línea anterior (si existe) para no duplicarla
sed -i "\|[[:space:]]${WP_PATH}[[:space:]]|d" /etc/fstab
echo "${IP_NFS}:${WP_PATH} ${WP_PATH} nfs ro,nfsvers=4.2,nosuid,nodev,noexec,_netdev 0 0" >> /etc/fstab
systemctl daemon-reload
if ! mountpoint -q "$WP_PATH"; then
  mount "$WP_PATH"
fi
# Nginx no arranca hasta que la carpeta está montada
mkdir -p /etc/systemd/system/nginx.service.d
cat > /etc/systemd/system/nginx.service.d/nfs.conf <<EOF
[Unit]
RequiresMountsFor=${WP_PATH}
EOF
systemctl daemon-reload

echo "[3/6] Configurando el sitio de Nginx"
cat > /etc/nginx/conf.d/seguridad.conf <<'EOF'
# No muestra la versión de Nginx en las cabeceras ni en las páginas de error
server_tokens off;
EOF
# Las comillas de 'EOF' evitan que Bash sustituya las variables propias de Nginx
cat > /etc/nginx/sites-available/wordpress <<'EOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    server_name _;
    root __WP_PATH__;
    index index.php index.html;

    # La IP real del visitante llega en X-Forwarded-For. Solo se acepta si la
    # petición viene del balanceador
    set_real_ip_from __IP_BALANCEADOR__;
    real_ip_header X-Forwarded-For;

    # Tamaño máximo de las peticiones, para poder subir ficheros grandes
    client_max_body_size __POST_MAX_SIZE__;

    # Cabecera con el nombre del servidor que da la respuesta
    add_header X-Servidor "__SERVIDOR__" always;

    # Las redirecciones de Nginx son relativas, para no perder el puerto 8443
    absolute_redirect off;

    # Enlaces permanentes: si no existe el fichero, responde index.php
    location / {
        try_files $uri $uri/ /index.php?$args;
    }

    # Nunca se ejecuta PHP dentro de la carpeta de subidas
    location ~* /wp-content/uploads/.*\.php$ {
        deny all;
    }

    # Ficheros que solo dan información sobre la instalación
    location ~* /(readme|license|licencia|changelog)\.(html|txt|md)$ {
        return 404;
    }

    # Los ficheros PHP se envían a PHP-FPM, en serverNFS, por un socket TCP
    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass __IP_NFS__:9000;
    }

    # No se permite acceder a los ficheros ocultos (.ht, .git...)
    location ~ /\. {
        deny all;
    }
}
EOF
sed -i -e "s|__WP_PATH__|${WP_PATH}|g" \
  -e "s|__IP_BALANCEADOR__|${IP_BALANCEADOR}|g" \
  -e "s|__POST_MAX_SIZE__|${POST_MAX_SIZE}|g" \
  -e "s|__IP_NFS__|${IP_NFS}|g" \
  -e "s|__SERVIDOR__|$(hostname)|g" \
  /etc/nginx/sites-available/wordpress
# Se activa el sitio de WordPress y se desactiva el de por defecto
ln -sf /etc/nginx/sites-available/wordpress /etc/nginx/sites-enabled/wordpress
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl restart nginx

echo "[4/6] Configurando el cortafuegos"
preparar_cortafuegos
# Solo el balanceador puede pedir páginas
ufw allow from "$IP_BALANCEADOR" to any port 80 proto tcp comment "HTTP desde el balanceador"
activar_cortafuegos

echo "[5/6] Comprobando el montaje"
df -h "$WP_PATH"

echo "[6/6] Comprobando que el servidor responde"
systemctl is-active nginx
# Petición local: muestra el código de respuesta y la cabecera con el nombre
curl -sI -H "Host: localhost:8443" http://127.0.0.1/ | grep -E "^HTTP|^X-Servidor" || true
echo "Servidor web $(hostname) preparado"
