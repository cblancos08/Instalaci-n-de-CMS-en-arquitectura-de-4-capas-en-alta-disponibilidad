#!/bin/bash
# Nodo del clúster MariaDB Galera. El mismo script sirve para los tres nodos:
# el Vagrantfile le pasa el número de nodo en NODO_NUMERO
set -euo pipefail

# Funciones comunes, quitando los saltos de línea de Windows
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
cargar_variables

# IP de este nodo y de los otros dos
NODOS=("$IP_DATOS1" "$IP_DATOS2" "$IP_DATOS3")
IP_NODO="${NODOS[$((NODO_NUMERO - 1))]}"
OTROS_NODOS=()
for ip in "${NODOS[@]}"; do
  if [[ "$ip" != "$IP_NODO" ]]; then
    OTROS_NODOS+=("$ip")
  fi
done

CONF_GALERA="/etc/mysql/mariadb.conf.d/60-galera.cnf"

# Estado del clúster visto desde este nodo (Primary si forma parte de él)
estado_cluster() {
  mariadb -N -e "SHOW STATUS LIKE 'wsrep_cluster_status'" 2>/dev/null | awk '{print $2}' || true
}

# Estado de este nodo (Synced cuando está al día)
estado_nodo() {
  mariadb -N -e "SHOW STATUS LIKE 'wsrep_local_state_comment'" 2>/dev/null | awk '{print $2}' || true
}

# Devuelve 0 si alguno de los otros nodos tiene Galera en marcha (puerto 4567)
hay_otro_nodo() {
  local ip
  for ip in "${OTROS_NODOS[@]}"; do
    if timeout 2 bash -c "</dev/tcp/${ip}/4567" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

echo "[1/6] Ajustando la resolución de nombres e instalando MariaDB y Galera"
ajustar_dns
apt-get update -qq
apt-get install -y -qq mariadb-server galera-4 rsync ufw

echo "[2/6] Configurando el cortafuegos"
preparar_cortafuegos
# MariaDB: solo desde la red interna. Quién puede entrar lo deciden los usuarios
ufw allow from "$RED_INTERNA" to any port 3306 proto tcp comment "MariaDB"
# Puertos de Galera, solo desde los otros dos nodos
for ip in "${OTROS_NODOS[@]}"; do
  ufw allow from "$ip" to any port 4567 proto tcp comment "Galera"
  ufw allow from "$ip" to any port 4567 proto udp comment "Galera"
  ufw allow from "$ip" to any port 4568 proto tcp comment "Galera IST"
  ufw allow from "$ip" to any port 4444 proto tcp comment "Galera SST"
done
activar_cortafuegos

echo "[3/6] Configurando Galera en el nodo ${NODO_NUMERO} (${IP_NODO})"
# Las comillas de EOF no van: Bash sustituye las variables del fichero
NUEVA_CONF="$(cat <<EOF
# Nodo del clúster Galera (creado por provision/bbdd.sh)
[mysqld]
# Solo escucha en la red interna
bind-address = ${IP_NODO}
# Requisitos de Galera: registro binario por filas, tablas InnoDB y
# autoincremento intercalado
binlog_format = row
default_storage_engine = InnoDB
innodb_autoinc_lock_mode = 2

[galera]
wsrep_on = ON
wsrep_provider = /usr/lib/galera/libgalera_smm.so
wsrep_cluster_name = "${GALERA_CLUSTER}"
# Direcciones de los tres nodos del clúster
wsrep_cluster_address = "gcomm://${IP_DATOS1},${IP_DATOS2},${IP_DATOS3}"
# Dirección y nombre de este nodo
wsrep_node_address = ${IP_NODO}
wsrep_node_name = $(hostname)
# Copia completa de los datos con rsync cuando un nodo entra en el clúster
wsrep_sst_method = rsync
# Galera también escucha solo en la red interna
wsrep_provider_options = "gmcast.listen_addr=tcp://${IP_NODO}:4567"
EOF
)"
CAMBIO=0
if [[ ! -f "$CONF_GALERA" || "$(cat "$CONF_GALERA")" != "$NUEVA_CONF" ]]; then
  printf '%s\n' "$NUEVA_CONF" > "$CONF_GALERA"
  CAMBIO=1
fi

echo "[4/6] Arrancando el nodo"
if [[ "$(estado_cluster)" == "Primary" && "$CAMBIO" -eq 0 ]]; then
  echo "El nodo ya forma parte del clúster y su configuración no ha cambiado"
elif hay_otro_nodo; then
  # Hay un clúster en marcha: al reiniciar, el nodo se une y recibe los datos
  echo "Uniendo el nodo al clúster"
  systemctl restart mariadb
elif [[ "$NODO_NUMERO" == "1" ]]; then
  # No hay ningún nodo activo: el primero crea el clúster
  echo "No hay ningún nodo activo: creando el clúster"
  systemctl stop mariadb
  galera_new_cluster
else
  echo "ERROR: no hay ningún nodo activo al que unirse" >&2
  exit 1
fi
systemctl enable mariadb

# Espera hasta un minuto a que el nodo esté sincronizado
for intento in $(seq 1 30); do
  if [[ "$(estado_nodo)" == "Synced" ]]; then
    break
  fi
  sleep 2
done

echo "[5/6] Creando la base de datos y los usuarios"
# Solo en el primer nodo: Galera copia los cambios a los demás
if [[ "$NODO_NUMERO" == "1" ]]; then
  mariadb <<EOF
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
-- El usuario de WordPress solo puede conectarse desde la IP de HAProxy
CREATE USER IF NOT EXISTS '${DB_USER}'@'${IP_HAPROXY}' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'${IP_HAPROXY}' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${IP_HAPROXY}';
-- Usuario sin contraseña ni permisos con el que HAProxy comprueba los nodos
CREATE USER IF NOT EXISTS 'haproxy'@'${IP_HAPROXY}';
-- Se quitan el usuario anónimo y la base de datos de pruebas, si existen
DROP USER IF EXISTS ''@'localhost';
DROP DATABASE IF EXISTS test;
EOF
else
  echo "Se crean en el primer nodo y Galera los copia a este"
fi

echo "[6/6] Comprobando el clúster"
mariadb -e "SHOW STATUS WHERE Variable_name IN \
  ('wsrep_cluster_size', 'wsrep_cluster_status', 'wsrep_local_state_comment');"
echo "Nodo $(hostname) del clúster Galera preparado"
