#!/bin/bash
# Funciones comunes que cargan todos los scripts de aprovisionamiento.
# No se ejecuta solo: cada script lo carga con source.

# Carpeta del proyecto, compartida por Vagrant con cada máquina
RAIZ="/vagrant"

# IP con la que Vagrant entra por SSH a través de la red NAT de VirtualBox
IP_VAGRANT="10.0.2.2"

export DEBIAN_FRONTEND=noninteractive

# Carga las variables de un fichero, quitando los saltos de línea de Windows
cargar_env() {
  set -a
  source <(sed 's/\r$//' "$1")
  set +a
}

# Se usa .env y, si no existe, los valores de ejemplo de .env.example
cargar_variables() {
  if [[ -f "$RAIZ/.env" ]]; then
    cargar_env "$RAIZ/.env"
  else
    echo "AVISO: no existe .env, se usan los valores de .env.example"
    cargar_env "$RAIZ/.env.example"
  fi
}

# En la red NAT de VirtualBox, cuando se piden a la vez las direcciones IPv4 e
# IPv6 de un nombre, se pierde una respuesta y cada consulta tarda 5 segundos.
# Las dos consultas se hacen de una en una. Se guarda como script de dhclient
# para que se mantenga al renovar la red
ajustar_dns() {
  cat > /etc/dhcp/dhclient-exit-hooks.d/dns-de-una-en-una <<'HOOK'
grep -q 'single-request-reopen' /etc/resolv.conf ||
  echo 'options single-request-reopen' >> /etc/resolv.conf
HOOK
  source /etc/dhcp/dhclient-exit-hooks.d/dns-de-una-en-una
}

# Deja el cortafuegos sin reglas, deniega todo lo que entra y solo permite el
# SSH de Vagrant. Cada script añade después sus propias reglas
preparar_cortafuegos() {
  ufw --force reset > /dev/null
  ufw default deny incoming
  ufw default allow outgoing
  ufw allow from "$IP_VAGRANT" to any port 22 proto tcp comment "SSH de Vagrant"
}

# Activa el cortafuegos y muestra las reglas
activar_cortafuegos() {
  ufw --force enable
  ufw status numbered
}
