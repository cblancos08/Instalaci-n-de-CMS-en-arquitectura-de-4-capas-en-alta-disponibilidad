#!/bin/bash
# Balanceador de base de datos: HAProxy reparte las conexiones de WordPress
# entre los tres nodos del clúster Galera
set -euo pipefail

# Funciones comunes, quitando los saltos de línea de Windows
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
cargar_variables

echo "[1/4] Ajustando la resolución de nombres e instalando HAProxy"
ajustar_dns
apt-get update -qq
apt-get install -y -qq haproxy curl ufw

echo "[2/4] Configurando HAProxy"
cat > /etc/haproxy/haproxy.cfg <<EOF
# Configuración de HAProxy (creada por provision/haproxy.sh)
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin
    stats timeout 30s
    user haproxy
    group haproxy
    daemon

defaults
    log     global
    option  dontlognull
    timeout connect 5s
    timeout check   2s
    # Las conexiones con la base de datos pueden pasar tiempo sin tráfico
    timeout client  1h
    timeout server  1h

# Clúster Galera: WordPress se conecta aquí en lugar de a un nodo
listen galera
    # Solo escucha en la red interna
    bind ${IP_HAPROXY}:3306
    # Reenvía conexiones TCP, no entiende SQL
    mode tcp
    option tcplog
    # Una conexión a cada nodo, por turnos
    balance roundrobin
    # Comprueba cada nodo entrando con el usuario haproxy
    option mysql-check user haproxy post-41
    # Cada 2 s; 3 fallos lo apartan y 2 aciertos lo recuperan
    default-server inter 2s fall 3 rise 2
    server serverdatosCesar  ${IP_DATOS1}:3306 check
    server serverdatos2Cesar ${IP_DATOS2}:3306 check
    server serverdatos3Cesar ${IP_DATOS3}:3306 check

# Panel de estadísticas, solo accesible desde la propia máquina
listen estadisticas
    bind 127.0.0.1:8404
    mode http
    stats enable
    stats uri /
    stats refresh 5s
    stats auth ${HAPROXY_STATS_USER}:${HAPROXY_STATS_PASS}
EOF
# La configuración tiene una contraseña: solo la leen root y haproxy
chown root:haproxy /etc/haproxy/haproxy.cfg
chmod 640 /etc/haproxy/haproxy.cfg
haproxy -c -f /etc/haproxy/haproxy.cfg
systemctl enable haproxy
systemctl restart haproxy

echo "[3/4] Configurando el cortafuegos"
preparar_cortafuegos
# Solo el servidor NFS, donde se ejecuta WordPress, usa la base de datos
ufw allow from "$IP_NFS" to any port 3306 proto tcp comment "MariaDB desde serverNFS"
activar_cortafuegos

echo "[4/4] Comprobando HAProxy"
systemctl is-active haproxy
echo "HAProxy preparado en ${IP_HAPROXY}:3306"
