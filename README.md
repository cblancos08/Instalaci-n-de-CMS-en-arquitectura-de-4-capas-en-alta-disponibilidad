# Instalación de CMS en arquitectura de 4 capas en alta disponibilidad

**César Blanco Salguero** · 2º ASIR · Implantación de Aplicaciones Web · IES Albarregas

## Índice

[Introducción](#introducción)

1. [Infraestructura y direccionamiento IP](#1-infraestructura-y-direccionamiento-ip)
2. [Despliegue de las máquinas con Vagrant](#2-despliegue-de-las-máquinas-con-vagrant)
3. [Variables de configuración](#3-variables-de-configuración)
4. [Funciones comunes de los scripts](#4-funciones-comunes-de-los-scripts)
5. [Capa 4: clúster MariaDB Galera](#5-capa-4-clúster-mariadb-galera)
6. [Capa 3: balanceador de base de datos HAProxy](#6-capa-3-balanceador-de-base-de-datos-haproxy)
7. [Capa 2: servidor NFS y PHP-FPM](#7-capa-2-servidor-nfs-y-php-fpm)
8. [Capa 2: servidores web](#8-capa-2-servidores-web)
9. [Capa 1: balanceador de carga](#9-capa-1-balanceador-de-carga)
10. [Cortafuegos](#10-cortafuegos)
11. [Comprobación del funcionamiento](#11-comprobación-del-funcionamiento)
12. [Cómo volver a arrancar el clúster Galera](#12-cómo-volver-a-arrancar-el-clúster-galera)

[Screencast](#screencast)

[Incidencias](#incidencias)

[Bibliografía](#bibliografía)

---

## Introducción

El objetivo de esta práctica es desplegar **WordPress** en una infraestructura en **alta disponibilidad** de 4 capas, en la que ninguna pieza importante esté sola:

* **Capa 1 (pública):** un balanceador de carga **Nginx**, la única máquina accesible desde fuera.
* **Capa 2 (*backend*):** dos servidores web **Nginx** y una máquina con un servidor **NFS** y el motor **PHP-FPM**. WordPress solo está en esa máquina: los servidores web lo montan por NFS y le envían el código PHP.
* **Capa 3:** un balanceador de base de datos **HAProxy**, que reparte las conexiones de WordPress entre los nodos del clúster.
* **Capa 4 (datos):** un clúster **MariaDB Galera** de tres nodos sincronizados.

Las capas 2, 3 y 4 están en una red interna a la que no llega la máquina anfitriona. Todo el despliegue se hace de forma automática con `vagrant up`, usando un script de Bash por cada papel. Además, el balanceador sirve la web por HTTPS.

## 1. Infraestructura y direccionamiento IP

### 1.1 Esquema

```mermaid
flowchart LR
    anfitrion["Anfitrión<br/>localhost:8080 y 8443"]

    subgraph red["Red interna redInternaCesar (192.168.10.0/24)"]
        direction LR
        lb["balanceadorCesar<br/>192.168.10.10<br/>Nginx"]
        web1["serverweb1Cesar<br/>192.168.10.11<br/>Nginx"]
        web2["serverweb2Cesar<br/>192.168.10.12<br/>Nginx"]
        nfs["serverNFSCesar<br/>192.168.10.20<br/>NFS + PHP-FPM"]
        proxy["proxyBBDDCesar<br/>192.168.10.30<br/>HAProxy"]
        db1["serverdatosCesar<br/>192.168.10.31"]
        db2["serverdatos2Cesar<br/>192.168.10.32"]
        db3["serverdatos3Cesar<br/>192.168.10.33"]
    end

    anfitrion -->|"puertos mapeados"| lb
    lb -->|"HTTP 80"| web1
    lb -->|"HTTP 80"| web2
    web1 -->|"NFS 2049 y PHP 9000"| nfs
    web2 -->|"NFS 2049 y PHP 9000"| nfs
    nfs -->|"MariaDB 3306"| proxy
    proxy --> db1
    proxy --> db2
    proxy --> db3
    db1 <-.->|"Galera"| db2
    db2 <-.->|"Galera"| db3
    db1 <-.->|"Galera"| db3
```

El recorrido de una petición es este:

1. El navegador del anfitrión pide la página en `https://localhost:8443`. Vagrant la lleva al puerto 443 del balanceador.
2. El balanceador la envía a uno de los dos servidores web, por turnos.
3. El servidor web sirve los ficheros estáticos desde la carpeta montada por NFS y envía el código PHP a PHP-FPM, en `serverNFSCesar`.
4. PHP-FPM ejecuta WordPress, que se conecta a la base de datos a través de HAProxy.
5. HAProxy envía la conexión a uno de los tres nodos del clúster Galera.

### 1.2 Máquinas y direcciones IP

Todas las máquinas usan Debian 12 y tienen dos interfaces: la red NAT de Vagrant (`eth0`), para salir a Internet, y la red interna `redInternaCesar` (`eth1`), para comunicarse entre ellas.

| Máquina | Capa | IP (red interna) | Memoria | Función |
| :--- | :--- | :--- | :--- | :--- |
| `balanceadorCesar` | 1 | `192.168.10.10` | 512 MB | Balanceador de carga Nginx con HTTPS |
| `serverweb1Cesar` | 2 | `192.168.10.11` | 512 MB | Servidor web Nginx |
| `serverweb2Cesar` | 2 | `192.168.10.12` | 512 MB | Servidor web Nginx |
| `serverNFSCesar` | 2 | `192.168.10.20` | 512 MB | Servidor NFS, PHP-FPM y WordPress |
| `proxyBBDDCesar` | 3 | `192.168.10.30` | 512 MB | Balanceador de base de datos HAProxy |
| `serverdatosCesar` | 4 | `192.168.10.31` | 1 GB | Nodo 1 del clúster Galera |
| `serverdatos2Cesar` | 4 | `192.168.10.32` | 1 GB | Nodo 2 del clúster Galera |
| `serverdatos3Cesar` | 4 | `192.168.10.33` | 1 GB | Nodo 3 del clúster Galera |

La infraestructura necesita unos 5,5 GB de memoria libres en el anfitrión. Si el equipo va justo, se baja la memoria de los nodos del clúster a 768 MB cambiando `memoria_nodo` en el `Vagrantfile`.

Solo el balanceador tiene puertos mapeados en el anfitrión:

| Puerto del anfitrión | Puerto del balanceador | Uso |
| :--- | :--- | :--- |
| 8080 | 80 | HTTP: redirige a HTTPS |
| 8443 | 443 | HTTPS: acceso a WordPress |

### 1.3 Estructura del proyecto

| Ruta | Contenido |
| :--- | :--- |
| `Vagrantfile` | Definición de las ocho máquinas virtuales y de la red |
| `provision/comun.sh` | Funciones que usan todos los scripts |
| `provision/bbdd.sh` | Nodo del clúster MariaDB Galera (el mismo para los tres) |
| `provision/haproxy.sh` | Balanceador de base de datos HAProxy |
| `provision/nfs.sh` | Servidor NFS, PHP-FPM y WordPress |
| `provision/web.sh` | Servidor web Nginx (el mismo para los dos) |
| `provision/balanceador.sh` | Balanceador de carga Nginx |
| `.env.example` | Variables de configuración con valores de ejemplo |
| `.gitignore` y `.gitattributes` | Ficheros que no se suben y saltos de línea de los scripts |
| `evidencias/` | Capturas de pantalla |
| `screencast/` | Vídeo de demostración |

## 2. Despliegue de las máquinas con Vagrant

### 2.1 Vagrantfile

Creo el `Vagrantfile` con el comando:

````pwsh
vagrant init debian/bookworm64
````

Configuración del `Vagrantfile`:

````ruby
# -*- mode: ruby -*-
# vi: set ft=ruby :

# Nombre de la red interna de VirtualBox. El anfitrión no tiene interfaz en ella
nombre_red = "redInternaCesar"

# Direccionamiento de la red interna. Se pasa a todos los scripts como variables
red = {
  "RED_INTERNA"    => "192.168.10.0/24",
  "IP_BALANCEADOR" => "192.168.10.10",
  "IP_WEB1"        => "192.168.10.11",
  "IP_WEB2"        => "192.168.10.12",
  "IP_NFS"         => "192.168.10.20",
  "IP_HAPROXY"     => "192.168.10.30",
  "IP_DATOS1"      => "192.168.10.31",
  "IP_DATOS2"      => "192.168.10.32",
  "IP_DATOS3"      => "192.168.10.33"
}

# Memoria en MB: 512 para cada máquina y 1024 para cada nodo del clúster.
# Si el equipo va justo de memoria, memoria_nodo se puede bajar a 768
memoria = 512
memoria_nodo = 1024

# Nodos del clúster Galera: nombre y variable con su IP
nodos = [
  ["serverdatosCesar",  "IP_DATOS1"],
  ["serverdatos2Cesar", "IP_DATOS2"],
  ["serverdatos3Cesar", "IP_DATOS3"]
]

# Servidores web: nombre y variable con su IP
webs = [
  ["serverweb1Cesar", "IP_WEB1"],
  ["serverweb2Cesar", "IP_WEB2"]
]

Vagrant.configure("2") do |config|
  # Imagen oficial de Debian 12 (Bookworm)
  config.vm.box = "debian/bookworm64"

  # Las máquinas se crean en este orden: primero el clúster, después HAProxy,
  # el NFS, los servidores web y, por último, el balanceador

  # Capa 4: clúster MariaDB Galera de tres nodos
  nodos.each_with_index do |(nombre, ip), indice|
    config.vm.define nombre do |nodo|
      nodo.vm.hostname = nombre
      nodo.vm.network "private_network", ip: red[ip], virtualbox__intnet: nombre_red
      nodo.vm.provider "virtualbox" do |vb|
        vb.name = nombre
        vb.memory = memoria_nodo
        vb.cpus = 1
        vb.linked_clone = true
      end
      # Mismo script para los tres nodos: solo cambia el número de nodo
      nodo.vm.provision "bbdd", type: "shell", path: "provision/bbdd.sh",
        env: red.merge("NODO_NUMERO" => (indice + 1).to_s)
    end
  end

  # Capa 3: balanceador de base de datos HAProxy
  config.vm.define "proxyBBDDCesar" do |proxy|
    proxy.vm.hostname = "proxyBBDDCesar"
    proxy.vm.network "private_network", ip: red["IP_HAPROXY"], virtualbox__intnet: nombre_red
    proxy.vm.provider "virtualbox" do |vb|
      vb.name = "proxyBBDDCesar"
      vb.memory = memoria
      vb.cpus = 1
      vb.linked_clone = true
    end
    proxy.vm.provision "haproxy", type: "shell", path: "provision/haproxy.sh", env: red
  end

  # Capa 2: servidor NFS con PHP-FPM y WordPress
  config.vm.define "serverNFSCesar" do |nfs|
    nfs.vm.hostname = "serverNFSCesar"
    nfs.vm.network "private_network", ip: red["IP_NFS"], virtualbox__intnet: nombre_red
    nfs.vm.provider "virtualbox" do |vb|
      vb.name = "serverNFSCesar"
      vb.memory = memoria
      vb.cpus = 1
      vb.linked_clone = true
    end
    nfs.vm.provision "nfs", type: "shell", path: "provision/nfs.sh", env: red
  end

  # Capa 2: servidores web Nginx
  webs.each do |(nombre, ip)|
    config.vm.define nombre do |web|
      web.vm.hostname = nombre
      web.vm.network "private_network", ip: red[ip], virtualbox__intnet: nombre_red
      web.vm.provider "virtualbox" do |vb|
        vb.name = nombre
        vb.memory = memoria
        vb.cpus = 1
        vb.linked_clone = true
      end
      # Mismo script para los dos servidores web
      web.vm.provision "web", type: "shell", path: "provision/web.sh", env: red
    end
  end

  # Capa 1: balanceador de carga Nginx, la única máquina con puertos mapeados
  config.vm.define "balanceadorCesar" do |lb|
    lb.vm.hostname = "balanceadorCesar"
    lb.vm.network "private_network", ip: red["IP_BALANCEADOR"], virtualbox__intnet: nombre_red
    lb.vm.network "forwarded_port", guest: 80, host: 8080, id: "http"
    lb.vm.network "forwarded_port", guest: 443, host: 8443, id: "https"
    lb.vm.provider "virtualbox" do |vb|
      vb.name = "balanceadorCesar"
      vb.memory = memoria
      vb.cpus = 1
      vb.linked_clone = true
    end
    lb.vm.provision "balanceador", type: "shell", path: "provision/balanceador.sh", env: red
  end
end
````

__Explicación:__

* `nombre_red`: red interna de VirtualBox (`virtualbox__intnet`). El anfitrión no tiene ninguna interfaz en ella, así que no llega a las capas 2, 3 y 4.
* `red`: direccionamiento de la red interna. Se lo paso a todos los scripts con `env:`, así las IP solo están en un sitio.
* `memoria` y `memoria_nodo`: 512 MB por máquina y 1 GB por nodo del clúster.
* `nodos` y `webs`: nombre e IP de cada nodo y de cada servidor web. Con `each` no repito el bloque de las máquinas iguales.
* `config.vm.box = "debian/bookworm64"`: imagen oficial de Debian 12.
* Orden de las máquinas: clúster, HAProxy, NFS, servidores web y balanceador. Así cada máquina encuentra al crearse lo que necesita.
* `vm.hostname` y `vb.name`: nombre de *host* de cada máquina y nombre en VirtualBox.
* `private_network` con `virtualbox__intnet`: conecta la segunda interfaz a la red interna con su IP fija.
* `vb.cpus = 1` y `vb.linked_clone = true`: una CPU por máquina y clones enlazados, que se crean más rápido.
* `NODO_NUMERO`: le dice al script de los nodos qué nodo es (el 1 crea el clúster).
* `forwarded_port`: solo en el balanceador. El puerto 8080 del anfitrión llega al 80 y el 8443 al 443.
* `vm.provision`: cada máquina ejecuta el script de su papel en el primer `vagrant up`.

### 2.2 Arranque de la infraestructura

Antes de empezar copio el fichero de variables, cambio las contraseñas y después creo todas las máquinas:

````pwsh
Copy-Item .env.example .env
notepad .env
vagrant up
````

__Explicación:__ `vagrant up` crea y aprovisiona las ocho máquinas. Al terminar, WordPress ya funciona en `https://localhost:8443` sin hacer nada a mano.

Compruebo el estado de las máquinas y los puertos mapeados:

````pwsh
vagrant status
vagrant port balanceadorCesar
vagrant port serverweb1Cesar
````

__Explicación:__

* `vagrant status`: las ocho máquinas aparecen en estado `running`.
* `vagrant port balanceadorCesar`: los puertos 80 → 8080 y 443 → 8443, además del 22 de SSH.
* `vagrant port serverweb1Cesar` (y el resto de máquinas): solo el puerto 22, que usa `vagrant ssh` y solo escucha en `127.0.0.1` del anfitrión.

![01_vagrant_status](evidencias/01_vagrant_status.png)

**Captura de pantalla donde se puede ver el estado de las máquinas y que solo el balanceador tiene puertos mapeados**

## 3. Variables de configuración

Las contraseñas, el nombre del sitio y el resto de variables se guardan en un fichero `.env`. Al repositorio solo subo `.env.example`, con valores de ejemplo:

````bash
# Valores de EJEMPLO. Copia este fichero como .env y cambia las contraseñas.
# Si no existe .env, los scripts usan estos valores.
# Las contraseñas no pueden llevar comillas simples (se usan dentro de SQL).
# Las direcciones IP no van aquí: las define el Vagrantfile.

# Base de datos de WordPress
DB_NAME="wordpress"
DB_USER="wp_usuario"
DB_PASS="Ejemplo_BD_1234"

# Nombre del clúster Galera
GALERA_CLUSTER="cluster_cesar"

# Panel de estadísticas de HAProxy (solo se abre desde la propia máquina)
HAPROXY_STATS_USER="estadisticas"
HAPROXY_STATS_PASS="Ejemplo_Stats_1234"

# Tamaño máximo de subida de ficheros (PHP) y de la petición completa (PHP y Nginx)
UPLOAD_MAX_SIZE="64M"
POST_MAX_SIZE="65M"

# Sitio WordPress. La carpeta es la misma en el servidor NFS y en los servidores web.
# La dirección usa el puerto 8443 que el Vagrantfile mapea en el balanceador
WP_PATH="/var/www/wordpress"
WP_URL="https://localhost:8443"
WP_TITLE="Blog de César Blanco Salguero"
WP_LOCALE="es_ES"
WP_TIMEZONE="Europe/Madrid"

# Tema, con versión fija para que el despliegue sea siempre igual
WP_THEME="astra"
WP_THEME_VERSION="4.14.4"

# Usuario administrador (no puede llamarse admin)
WP_ADMIN_USER="cesar_gestor"
WP_ADMIN_PASS="Ejemplo_Admin_1234"
WP_ADMIN_EMAIL="gestor@example.com"

# Certificado autofirmado del balanceador: días de validez, datos y nombres alternativos (SAN)
SSL_DAYS="365"
SSL_SUBJECT="/C=ES/ST=Badajoz/L=Mérida/O=IES Albarregas/OU=ASIR/CN=localhost"
SSL_SAN="DNS:localhost,IP:127.0.0.1"

# Límite de intentos de inicio de sesión y duración del bloqueo en segundos
LOGIN_MAX_INTENTOS="4"
LOGIN_SEGUNDOS_BLOQUEO="1200"
# Versión del plugin Limit Login Attempts Reloaded
LOGIN_PLUGIN_VERSION="3.4.12"
````

__Explicación:__

* `DB_NAME`, `DB_USER` y `DB_PASS`: base de datos y usuario de WordPress. Las contraseñas no pueden llevar comillas simples, porque van dentro de órdenes SQL.
* `GALERA_CLUSTER`: nombre del clúster. Los tres nodos tienen que usar el mismo.
* `HAPROXY_STATS_USER` y `HAPROXY_STATS_PASS`: usuario y contraseña del panel de estadísticas de HAProxy.
* `UPLOAD_MAX_SIZE` y `POST_MAX_SIZE`: tamaño máximo de los ficheros que se suben y de la petición completa.
* `WP_PATH`: carpeta de WordPress, la misma en el servidor NFS y en los servidores web.
* `WP_URL`: dirección del sitio desde el anfitrión.
* `WP_TITLE`, `WP_LOCALE` y `WP_TIMEZONE`: título con mi nombre, idioma y zona horaria.
* `WP_THEME` y `WP_THEME_VERSION`: tema instalado y su versión.
* `WP_ADMIN_*`: datos del administrador, que no se llama `admin`.
* `SSL_*`: validez, datos y nombres alternativos del certificado del balanceador.
* `LOGIN_*`: intentos de inicio de sesión permitidos, duración del bloqueo y versión del plugin que los limita.
* Las direcciones IP no están aquí: las define el `Vagrantfile`.

Con el fichero `.gitignore` evito subir al repositorio las contraseñas y las carpetas locales:

````
.env
.vagrant/
````

__Explicación:__

* `.env`: contiene las contraseñas reales.
* `.vagrant/`: estado local de las máquinas y sus claves SSH.

Además, con el fichero `.gitattributes` me aseguro de que los scripts tengan siempre saltos de línea de Linux, aunque el repositorio se clone en Windows:

````
# Los scripts y los ficheros de configuración se guardan siempre con saltos de
# línea de Linux, aunque el repositorio se clone en Windows
*.sh         text eol=lf
.env.example text eol=lf
Vagrantfile  text eol=lf
````

__Explicación:__ con saltos de línea de Windows (`CRLF`), Bash fallaría al ejecutar los scripts dentro de las máquinas.

## 4. Funciones comunes de los scripts

Lo que necesitan todos los scripts (cargar las variables, ajustar el DNS y preparar el cortafuegos) está en `provision/comun.sh`, que cada script carga al empezar:

````bash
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
````

__Explicación:__

* `RAIZ="/vagrant"`: carpeta del proyecto, que Vagrant comparte con todas las máquinas.
* `IP_VAGRANT="10.0.2.2"`: IP desde la que Vagrant entra por SSH.
* `DEBIAN_FRONTEND=noninteractive`: la instalación de paquetes no hace preguntas.
* `cargar_env` y `cargar_variables`: cargan `.env` o, si no existe, `.env.example`, quitando los saltos de línea de Windows.
* `ajustar_dns`: añade la opción `single-request-reopen`. Sin ella, la red NAT de VirtualBox puede perder respuestas DNS y cada consulta tarda 5 segundos.
* `preparar_cortafuegos`: borra las reglas, deniega todo lo que entra y permite solo el SSH de Vagrant. Así el script se puede repetir sin duplicar reglas.
* `activar_cortafuegos`: activa `ufw` y muestra las reglas.

Cada script carga este fichero con:

````bash
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
````

__Explicación:__ `sed` quita los saltos de línea de Windows antes de cargarlo.

## 5. Capa 4: clúster MariaDB Galera

**Galera** convierte varios servidores MariaDB en un clúster **multimaestro**: todos los nodos tienen todos los datos y aceptan lecturas y escrituras. Cada transacción se copia a los demás nodos antes de confirmarse, así que están siempre sincronizados. Un nodo que entra recibe una copia completa (**SST**) o solo lo que le falta (**IST**).

Uso tres nodos porque Galera necesita ver a más de la mitad (**quórum**): si cae uno, quedan dos de tres y el clúster sigue funcionando.

### 5.1 Script `bbdd.sh`

Creo el script `provision/bbdd.sh`, el mismo para los tres nodos:

````bash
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
````

__Explicación:__

* `NODO_NUMERO`: con él, el script sabe su IP (`IP_NODO`) y las de los otros dos nodos (`OTROS_NODOS`).
* `estado_cluster`, `estado_nodo` y `hay_otro_nodo`: consultan si el clúster está `Primary`, si el nodo está `Synced` y si otro nodo tiene Galera en marcha.
* **Paso 1:** instala `mariadb-server`, `galera-4`, `rsync` (para copiar los datos) y `ufw`.
* **Paso 2:** cortafuegos. El puerto 3306 solo se abre a la red interna, y los puertos de Galera solo a los otros dos nodos: 4567 (comunicación del clúster), 4568 (IST) y 4444 (SST).
* **Paso 3:** crea `/etc/mysql/mariadb.conf.d/60-galera.cnf`:
  * `bind-address`: MariaDB solo escucha en la IP de la red interna.
  * `binlog_format = row`, `default_storage_engine = InnoDB` e `innodb_autoinc_lock_mode = 2`: requisitos de Galera.
  * `wsrep_on` y `wsrep_provider`: activan Galera.
  * `wsrep_cluster_name` y `wsrep_cluster_address`: nombre del clúster y direcciones de los tres nodos.
  * `wsrep_node_address` y `wsrep_node_name`: IP y nombre de este nodo; es lo único que cambia entre los tres.
  * `wsrep_sst_method = rsync`: la copia completa de datos se hace con `rsync`.
  * `gmcast.listen_addr`: Galera también escucha solo en la red interna.
  * Solo se reescribe si ha cambiado (`CAMBIO`).
* **Paso 4:** arranque del nodo, que depende de la situación:
  * Si el nodo ya está en el clúster y no ha cambiado nada, no hace nada.
  * Si otro nodo tiene Galera en marcha, reinicia MariaDB y se une al clúster.
  * Si no hay ningún nodo activo y es el primero, para MariaDB y crea el clúster con `galera_new_cluster`.
  * Después espera a que el nodo esté sincronizado (`Synced`).
* **Paso 5:** solo en el primer nodo, porque Galera copia los cambios a los demás:
  * Crea la base de datos `wordpress` con `utf8mb4`.
  * Crea `wp_usuario` **solo para la IP de HAProxy** (`192.168.10.30`), que es desde donde los nodos ven llegar a WordPress. Si alguien entra directamente a un nodo, MariaDB lo rechaza.
  * Crea el usuario `haproxy`, sin contraseña ni permisos, con el que HAProxy comprueba cada nodo.
  * Borra el usuario anónimo y la base de datos `test`, si existen.
* **Paso 6:** muestra el tamaño y el estado del clúster.

### 5.2 Ejecución del script

Vagrant ejecuta el script en los tres nodos con el primer `vagrant up`. Para lanzarlo de nuevo:

````pwsh
vagrant provision serverdatosCesar --provision-with bbdd
````

__Explicación:__ al terminar muestra que el nodo está preparado y el tamaño del clúster.

### 5.3 Comprobación del clúster

Entro en cada nodo (`vagrant ssh serverdatosCesar`, `vagrant ssh serverdatos2Cesar` y `vagrant ssh serverdatos3Cesar`) y ejecuto:

````bash
sudo mariadb -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size', 'wsrep_cluster_status', 'wsrep_local_state_comment');"
sudo ss -tlnp | grep -E '3306|4567'
````

__Explicación:__

* `wsrep_cluster_size`: el clúster tiene 3 nodos.
* `wsrep_cluster_status`: `Primary`, el nodo está en el clúster principal.
* `wsrep_local_state_comment`: `Synced`, el nodo está al día.
* `ss -tlnp`: MariaDB (3306) y Galera (4567) solo escuchan en la IP de la red interna del nodo.

![02_galera_estado](evidencias/02_galera_estado.png)

**Captura de pantalla donde se puede ver que los tres nodos están en un clúster de tamaño 3, Primary y Synced**

### 5.4 Comprobación de los usuarios

En cualquiera de los nodos:

````bash
sudo mariadb -e "SELECT User, Host FROM mysql.user;"
sudo mariadb -e "SHOW GRANTS FOR 'wp_usuario'@'192.168.10.30';"
sudo mariadb -e "SHOW DATABASES;"
````

__Explicación:__

* `wp_usuario` y `haproxy` solo existen para el *host* `192.168.10.30`, la IP de HAProxy.
* `SHOW GRANTS`: `wp_usuario` tiene todos los privilegios solo sobre la base de datos `wordpress`.
* `SHOW DATABASES`: `wordpress` aparece aunque solo se creó en el primer nodo; Galera la ha copiado.

![03_galera_usuarios](evidencias/03_galera_usuarios.png)

**Captura de pantalla donde se pueden ver los usuarios, sus permisos y la base de datos replicada**

## 6. Capa 3: balanceador de base de datos HAProxy

WordPress solo admite una dirección de base de datos. **HAProxy** le da esa dirección y reparte las conexiones entre los tres nodos, en modo TCP. Además, comprueba cada nodo y deja de usar el que no responde.

### 6.1 Script `haproxy.sh`

Creo el script `provision/haproxy.sh`:

````bash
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
````

__Explicación:__

* **Paso 1:** instala HAProxy, `curl` (para consultar el panel de estadísticas) y `ufw`.
* **Paso 2:** escribe la configuración completa en `/etc/haproxy/haproxy.cfg`:
  * `global` y `defaults`: valores generales. Los tiempos de espera son de una hora porque una conexión con la base de datos puede estar mucho tiempo sin tráfico.
  * `listen galera`: escucha en `192.168.10.30:3306`, solo en la red interna.
  * `mode tcp`: reenvía conexiones, no peticiones HTTP.
  * `balance roundrobin`: cada conexión nueva va a un nodo, por turnos. El ejemplo de clase usa `balance source`, pero con un solo cliente (`serverNFSCesar`) todo iría al mismo nodo.
  * `option mysql-check user haproxy post-41`: comprueba cada nodo entrando en MariaDB con el usuario `haproxy`.
  * `default-server inter 2s fall 3 rise 2`: comprueba cada nodo cada 2 segundos; tras 3 fallos lo aparta y tras 2 respuestas lo recupera.
  * `server`: los tres nodos, con su nombre, su IP y `check` para comprobarlos.
  * `listen estadisticas`: panel con el estado de cada nodo, solo en `127.0.0.1:8404` y con contraseña.
* `chmod 640`: solo `root` y el grupo `haproxy` leen la configuración, que tiene la contraseña del panel.
* `haproxy -c`: comprueba la sintaxis antes de reiniciar.
* **Paso 3:** cortafuegos. El puerto 3306 solo se abre a `serverNFSCesar`, donde se ejecuta WordPress.

### 6.2 Ejecución del script

Vagrant lo ejecuta después de crear el clúster. Para lanzarlo de nuevo:

````pwsh
vagrant provision proxyBBDDCesar --provision-with haproxy
````

__Explicación:__ al terminar muestra `HAProxy preparado en 192.168.10.30:3306`.

### 6.3 Comprobación de HAProxy

Entro en la máquina (`vagrant ssh proxyBBDDCesar`) y ejecuto:

````bash
sudo systemctl status haproxy --no-pager -n 0
sudo ss -tlnp | grep haproxy
curl -s -u estadisticas "http://127.0.0.1:8404/;csv" | cut -d, -f1,2,18 | grep -v BACKEND
````

__Explicación:__

* `systemctl status`: HAProxy está `active (running)`.
* `ss -tlnp`: escucha en `192.168.10.30:3306` (red interna) y en `127.0.0.1:8404` (panel, solo en local).
* `curl ... ;csv`: pide el panel en formato CSV (`curl` pide la contraseña sin mostrarla) y `cut` deja el nombre y el estado de cada servidor: los tres nodos están `UP`.

![04_haproxy_estado](evidencias/04_haproxy_estado.png)

**Captura de pantalla donde se puede ver HAProxy en marcha y los tres nodos en estado UP**

## 7. Capa 2: servidor NFS y PHP-FPM

En esta máquina están los ficheros de WordPress y el motor PHP-FPM:

* **NFS** comparte la carpeta de WordPress con los servidores web, que la ven como un disco local. Una imagen subida se guarda una vez y la ven los dos.
* **PHP-FPM** escucha por un socket TCP, para que los servidores web le envíen el código PHP desde otras máquinas.
* **WordPress** se conecta a la base de datos a través de HAProxy.

### 7.1 Script `nfs.sh`

Creo el script `provision/nfs.sh`:

````bash
#!/bin/bash
# Servidor NFS y motor PHP-FPM. WordPress solo está en esta máquina: se
# exporta por NFS a los servidores web y PHP-FPM ejecuta su código
set -euo pipefail

# Funciones comunes, quitando los saltos de línea de Windows
source <(sed 's/\r$//' /vagrant/provision/comun.sh)
cargar_variables

if [[ "${WP_ADMIN_USER,,}" == "admin" ]]; then
  echo "ERROR: el usuario administrador no puede llamarse admin" >&2
  exit 1
fi

# Ejecuta WP-CLI como www-data, para no dejar ficheros propiedad de root
wp_cli() {
  runuser -u www-data -- env WP_CLI_CACHE_DIR=/tmp/wp-cli-cache \
    /usr/local/bin/wp --path="$WP_PATH" "$@"
}

# Publica una página o una entrada si no existe otra con la misma dirección
crear_contenido() {
  local tipo="$1" direccion="$2" titulo="$3" texto="$4"
  if [[ -z "$(wp_cli post list --post_type="$tipo" --name="$direccion" --format=ids)" ]]; then
    wp_cli post create --user="$WP_ADMIN_USER" --post_type="$tipo" \
      --post_status=publish --post_name="$direccion" \
      --post_title="$titulo" --post_content="$texto"
  fi
}

echo "[1/11] Ajustando la resolución de nombres e instalando los paquetes"
ajustar_dns
apt-get update -qq
apt-get install -y -qq nfs-kernel-server php-fpm php-cli php-mysql php-curl \
  php-gd php-mbstring php-xml php-zip php-intl mariadb-client curl \
  ca-certificates cron ufw

# Versión de PHP instalada (en Debian 12 es la 8.2)
PHP_VER="$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')"

echo "[2/11] Configurando PHP-FPM para escuchar por TCP"
POOL="/etc/php/${PHP_VER}/fpm/pool.d/www.conf"
# Escucha en la IP de la red interna, en lugar de en un socket UNIX
sed -i -E "s|^;?listen = .*|listen = ${IP_NFS}:9000|" "$POOL"
# Solo acepta peticiones de los dos servidores web
sed -i -E "s|^;?listen\.allowed_clients = .*|listen.allowed_clients = ${IP_WEB1},${IP_WEB2}|" "$POOL"
cat > "/etc/php/${PHP_VER}/fpm/conf.d/99-wordpress.ini" <<EOF
; Tamaño máximo de los ficheros que se pueden subir
upload_max_filesize = ${UPLOAD_MAX_SIZE}
; La petición completa tiene que ser algo mayor que el fichero
post_max_size = ${POST_MAX_SIZE}
; Impide que PHP ejecute un fichero distinto del que se le pide
cgi.fix_pathinfo = 0
; No anuncia la versión de PHP en las cabeceras
expose_php = Off
EOF
systemctl restart "php${PHP_VER}-fpm"

echo "[3/11] Instalando WP-CLI"
curl -fsSL -o /usr/local/bin/wp \
  https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
chmod 755 /usr/local/bin/wp

echo "[4/11] Esperando a que la base de datos responda a través de HAProxy"
# MYSQL_PWD evita que la contraseña aparezca en la lista de procesos
conectado=0
for intento in $(seq 1 30); do
  if MYSQL_PWD="$DB_PASS" mariadb -h "$IP_HAPROXY" -u "$DB_USER" \
    -e "SELECT 1" "$DB_NAME" > /dev/null 2>&1; then
    conectado=1
    break
  fi
  sleep 5
done
if [[ "$conectado" -eq 0 ]]; then
  echo "ERROR: no se puede conectar con la base de datos a través de HAProxy" >&2
  exit 1
fi

echo "[5/11] Descargando WordPress en el idioma ${WP_LOCALE}"
mkdir -p "$WP_PATH"
chown www-data:www-data "$WP_PATH"
cd "$WP_PATH"
if [[ ! -f "$WP_PATH/wp-load.php" ]]; then
  # El paquete traducido de una versión nueva puede tardar en publicarse. Si no
  # existe, se descarga la versión en inglés y el idioma se añade más adelante
  if ! wp_cli core download --locale="$WP_LOCALE"; then
    echo "AVISO: no hay paquete en ${WP_LOCALE}, se descarga la versión en inglés"
    wp_cli core download
  fi
fi

echo "[6/11] Creando wp-config.php para trabajar detrás del balanceador"
if [[ ! -f "$WP_PATH/wp-config.php" ]]; then
  # El código que llega por la entrada estándar se añade a wp-config.php
  wp_cli config create --dbname="$DB_NAME" --dbuser="$DB_USER" \
    --dbpass="$DB_PASS" --dbhost="$IP_HAPROXY" --locale="$WP_LOCALE" \
    --extra-php <<'PHP'
// El balanceador avisa con X-Forwarded-Proto de que el visitante ha entrado
// por HTTPS. Sin esto, WordPress cree que está en HTTP y redirige sin parar
if ( isset( $_SERVER['HTTP_X_FORWARDED_PROTO'] )
     && 'https' === $_SERVER['HTTP_X_FORWARDED_PROTO'] ) {
    $_SERVER['HTTPS'] = 'on';
}
PHP
fi
# La base de datos siempre a través de HAProxy
wp_cli config set DB_HOST "$IP_HAPROXY"
# Dirección pública del sitio: la del balanceador, nunca la de un servidor web
wp_cli config set WP_HOME "$WP_URL"
wp_cli config set WP_SITEURL "$WP_URL"
# El panel de administración solo se puede usar con HTTPS
wp_cli config set FORCE_SSL_ADMIN true --raw
# Quita del panel el editor de ficheros de temas y plugins
wp_cli config set DISALLOW_FILE_EDIT true --raw
# Las tareas programadas las lanza cron (paso 10), no las visitas
wp_cli config set DISABLE_WP_CRON true --raw

echo "[7/11] Instalando WordPress"
if ! wp_cli core is-installed; then
  wp_cli core install --url="$WP_URL" --title="$WP_TITLE" \
    --admin_user="$WP_ADMIN_USER" --admin_password="$WP_ADMIN_PASS" \
    --admin_email="$WP_ADMIN_EMAIL" --locale="$WP_LOCALE" --skip-email
fi
wp_cli language core install "$WP_LOCALE" --activate
wp_cli option update blogname "$WP_TITLE"
wp_cli option update timezone_string "$WP_TIMEZONE"
wp_cli rewrite structure '/%postname%/'

echo "[8/11] Instalando el tema, el plugin de seguridad y el contenido"
# Se instala la versión fijada, o se cambia a ella si hay otra instalada
if [ "$(wp_cli theme get "$WP_THEME" --field=version 2>/dev/null)" != "$WP_THEME_VERSION" ]; then
  wp_cli theme install "$WP_THEME" --version="$WP_THEME_VERSION" --force
fi
wp_cli theme activate "$WP_THEME"
# Plugin que limita los intentos de inicio de sesión
if [ "$(wp_cli plugin get limit-login-attempts-reloaded --field=version 2>/dev/null)" != "$LOGIN_PLUGIN_VERSION" ]; then
  wp_cli plugin install limit-login-attempts-reloaded --version="$LOGIN_PLUGIN_VERSION" --force
fi
wp_cli plugin activate limit-login-attempts-reloaded
wp_cli option update limit_login_allowed_retries "$LOGIN_MAX_INTENTOS"
wp_cli option update limit_login_lockout_duration "$LOGIN_SEGUNDOS_BLOQUEO"
# Se borran los temas y plugins que no se usan: aunque estén inactivos, sus
# ficheros siguen en el servidor y pueden tener fallos de seguridad
for tema in $(wp_cli theme list --status=inactive --field=name); do
  wp_cli theme delete "$tema"
done
for plugin in $(wp_cli plugin list --status=inactive --field=name); do
  wp_cli plugin delete "$plugin"
done
wp_cli language theme install --all "$WP_LOCALE"
wp_cli language plugin install --all "$WP_LOCALE"
# El contenido de ejemplo en inglés solo existe si se instaló ese paquete
for direccion in hello-world sample-page privacy-policy; do
  id="$(wp_cli post list --post_type=post,page --post_status=any \
    --name="$direccion" --format=ids)"
  if [[ -n "$id" ]]; then
    wp_cli post delete "$id" --force
  fi
done
if wp_cli term get category uncategorized --by=slug > /dev/null 2>&1; then
  wp_cli term update category uncategorized --by=slug --name=General --slug=general
fi
crear_contenido page quienes-somos "Quiénes somos" \
  "<!-- wp:paragraph --><p>Soy César Blanco Salguero, alumno de 2º de ASIR del IES Albarregas. En esta web publico mis prácticas.</p><!-- /wp:paragraph -->"
crear_contenido post wordpress-en-alta-disponibilidad "WordPress en alta disponibilidad" \
  "<!-- wp:paragraph --><p>Esta web funciona sobre ocho máquinas: un balanceador Nginx, dos servidores web, un servidor NFS con PHP-FPM, HAProxy y un clúster MariaDB Galera de tres nodos. Si cae un servidor web o un nodo de la base de datos, la web sigue funcionando.</p><!-- /wp:paragraph -->"

echo "[9/11] Reforzando la seguridad de WordPress"
# Los plugins de mu-plugins se cargan siempre y no se desactivan desde el panel
mkdir -p "$WP_PATH/wp-content/mu-plugins"
cat > "$WP_PATH/wp-content/mu-plugins/ocultar-version.php" <<'EOF'
<?php
/**
 * Plugin Name: Ocultar la versión de WordPress
 * Description: Evita que la versión de WordPress aparezca en las páginas y en los canales RSS.
 */

// Quita la etiqueta "generator" de las páginas y de los canales RSS y Atom
remove_action( 'wp_head', 'wp_generator' );
add_filter( 'the_generator', '__return_empty_string' );

// Quita la versión del resto de lugares de los canales (RDF y OPML)
add_filter( 'get_bloginfo_rss', function ( $valor, $dato ) {
    return 'version' === $dato ? '' : $valor;
}, 10, 2 );

// En las direcciones de CSS y JavaScript cambia ?ver=<versión> por un código,
// que sigue cambiando con cada actualización pero no revela la versión
function iaw_ocultar_version( $direccion ) {
    $version = get_bloginfo( 'version' );
    if ( is_string( $direccion ) && false !== strpos( $direccion, 'ver=' . $version ) ) {
        $direccion = add_query_arg( 'ver', substr( wp_hash( $version ), 0, 8 ), $direccion );
    }
    return $direccion;
}
add_filter( 'style_loader_src', 'iaw_ocultar_version', 9999 );
add_filter( 'script_loader_src', 'iaw_ocultar_version', 9999 );
add_filter( 'script_module_loader_src', 'iaw_ocultar_version', 9999 );
EOF
# Ficheros que solo dan información sobre la instalación y sus versiones
rm -f "$WP_PATH/readme.html" "$WP_PATH/license.txt" "$WP_PATH/licencia.txt" \
  "$WP_PATH/wp-config-sample.php"
find "$WP_PATH/wp-content/themes" "$WP_PATH/wp-content/plugins" -type f \
  \( -iname 'readme.txt' -o -iname 'readme.md' -o -iname 'license.txt' \
  -o -iname 'changelog.txt' -o -iname 'changelog.md' \) -delete

echo "[10/11] Ajustando permisos y programando las tareas de WordPress"
chown -R www-data:www-data "$WP_PATH"
find "$WP_PATH" -type d -exec chmod 755 {} +
find "$WP_PATH" -type f -exec chmod 644 {} +
chmod 640 "$WP_PATH/wp-config.php"
# WordPress no puede llamarse a sí mismo desde esta máquina (su dirección es la
# del balanceador), así que cron lanza sus tareas programadas cada 5 minutos
cat > /etc/cron.d/wordpress <<EOF
# Tareas programadas de WordPress (creado por provision/nfs.sh)
*/5 * * * * www-data WP_CLI_CACHE_DIR=/tmp/wp-cli-cache /usr/local/bin/wp --path=${WP_PATH} cron event run --due-now --quiet
EOF

echo "[11/11] Exportando WordPress por NFS y configurando el cortafuegos"
mkdir -p /etc/exports.d
cat > /etc/exports.d/wordpress.exports <<EOF
# Solo los dos servidores web, en solo lectura y con root_squash
${WP_PATH} ${IP_WEB1}(ro,sync,no_subtree_check,root_squash) ${IP_WEB2}(ro,sync,no_subtree_check,root_squash)
EOF
systemctl enable nfs-kernel-server
systemctl restart nfs-kernel-server
exportfs -ra
exportfs -v
preparar_cortafuegos
for ip in "$IP_WEB1" "$IP_WEB2"; do
  ufw allow from "$ip" to any port 2049 proto tcp comment "NFS"
  ufw allow from "$ip" to any port 9000 proto tcp comment "PHP-FPM"
done
activar_cortafuegos

systemctl is-active nfs-kernel-server "php${PHP_VER}-fpm"
echo "WordPress instalado en ${WP_PATH} y exportado por NFS"
````

__Explicación:__

* `wp_cli`: ejecuta WP-CLI como `www-data`, para no dejar ficheros de `root`.
* `crear_contenido`: crea una página o una entrada solo si no existe.
* **Paso 1:** instala NFS, PHP-FPM con las extensiones de WordPress, el cliente de MariaDB, `cron` y `ufw`.
* **Paso 2:** PHP-FPM:
  * `listen = 192.168.10.20:9000`: escucha por TCP en la red interna.
  * `listen.allowed_clients`: solo acepta peticiones de los dos servidores web.
  * `99-wordpress.ini`: tamaño de subida, `cgi.fix_pathinfo = 0` y `expose_php = Off` (PHP no muestra su versión).
* **Paso 3:** instala WP-CLI.
* **Paso 4:** espera a que la base de datos responda a través de HAProxy. `MYSQL_PWD` evita que la contraseña se vea en los procesos.
* **Paso 5:** descarga WordPress en español o, si el paquete todavía no está publicado, en inglés.
* **Paso 6:** crea `wp-config.php` preparado para trabajar detrás de un balanceador:
  * `DB_HOST`: la IP de HAProxy, nunca la de un nodo.
  * Código de `--extra-php`: a los servidores web la petición les llega por HTTP. El balanceador indica en `X-Forwarded-Proto` que era HTTPS y este código se lo dice a WordPress. Sin él, WordPress redirige sin parar.
  * `WP_HOME` y `WP_SITEURL`: la dirección del balanceador, para no redirigir nunca a un servidor web.
  * `FORCE_SSL_ADMIN`: el panel solo se puede usar con HTTPS.
  * `DISALLOW_FILE_EDIT`: quita del panel el editor de temas y plugins.
  * `DISABLE_WP_CRON`: las tareas programadas no se lanzan con las visitas, sino con `cron` (paso 10).
  * Como solo hay un `wp-config.php`, los dos servidores web usan las mismas claves y la sesión se mantiene al cambiar de servidor.
* **Paso 7:** instala WordPress con la dirección del balanceador, mi nombre en el título, el idioma, la zona horaria y los enlaces permanentes.
* **Paso 8:** tema y contenido:
  * Instala y activa el tema Astra en la versión de `.env` (con `--force` si hay otra instalada).
  * Instala el plugin Limit Login Attempts Reloaded y configura los intentos y el bloqueo.
  * Borra los temas y plugins inactivos, que podrían tener fallos de seguridad.
  * Borra el contenido de ejemplo y publica la página *Quiénes somos* y la entrada *WordPress en alta disponibilidad*.
* **Paso 9:** refuerzo de la seguridad, para dar la menor información posible a un atacante:
  * `ocultar-version.php`: plugin *must-use* que quita la versión de WordPress de las páginas, del RSS y de las direcciones de CSS y JavaScript.
  * Borra `readme.html`, `license.txt`, `wp-config-sample.php` y los ficheros informativos de temas y plugins.
* **Paso 10:** permisos y tareas programadas:
  * Los ficheros son de `www-data`, con permisos 755 en las carpetas, 644 en los ficheros y 640 en `wp-config.php`.
  * `/etc/cron.d/wordpress`: lanza las tareas programadas cada 5 minutos, porque WordPress no puede llamarse a sí mismo desde esta máquina.
* **Paso 11:** exportación NFS y cortafuegos:
  * `/etc/exports.d/wordpress.exports`: exporta la carpeta **solo a los dos servidores web**.
  * `ro`: solo lectura. Quien escribe es PHP-FPM, en esta máquina, así que aunque alguien tomara un servidor web no podría modificar WordPress.
  * `root_squash`: el `root` de los servidores web no tiene privilegios aquí.
  * `sync`: confirma las escrituras cuando ya están en el disco.
  * `no_subtree_check`: no comprueba las subcarpetas en cada acceso.
  * `exportfs -ra` aplica la exportación y `exportfs -v` la muestra.
  * Cortafuegos: los puertos 2049 (NFS) y 9000 (PHP-FPM) solo se abren a los dos servidores web.

### 7.2 Ejecución del script

Vagrant lo ejecuta después de HAProxy. Para lanzarlo de nuevo:

````pwsh
vagrant provision serverNFSCesar --provision-with nfs
````

__Explicación:__ al terminar muestra `WordPress instalado en /var/www/wordpress y exportado por NFS`.

### 7.3 Comprobación de NFS y PHP-FPM

Entro en la máquina (`vagrant ssh serverNFSCesar`) y ejecuto:

````bash
sudo exportfs -v
sudo ss -tlnp | grep -E '2049|9000'
grep -E '^listen' /etc/php/8.2/fpm/pool.d/www.conf
````

__Explicación:__

* `exportfs -v`: `/var/www/wordpress` solo se exporta a `192.168.10.11` y `192.168.10.12`, con `ro` y `root_squash`.
* `ss -tlnp`: NFS escucha en el puerto 2049 y PHP-FPM (`php-fpm8.2`) en `192.168.10.20:9000`, por TCP.
* `grep`: la configuración de PHP-FPM con la IP y los dos clientes permitidos.

![05_nfs_phpfpm](evidencias/05_nfs_phpfpm.png)

**Captura de pantalla donde se puede ver la exportación NFS y PHP-FPM escuchando por TCP**

### 7.4 Comprobación de WordPress

````bash
cd /var/www/wordpress
sudo grep -E "DB_HOST|WP_HOME|WP_SITEURL|FORCE_SSL_ADMIN|DISALLOW_FILE_EDIT|DISABLE_WP_CRON|HTTP_X_FORWARDED_PROTO" wp-config.php
sudo -u www-data wp option get blogname
sudo -u www-data wp theme list
sudo -u www-data wp post list --post_type=post,page
````

__Explicación:__

* `grep`: `DB_HOST` es la IP de HAProxy, la dirección es `https://localhost:8443` y está el código de `X-Forwarded-Proto`.
* `wp option get blogname`: el título con mi nombre.
* `wp theme list`: solo está instalado Astra, que es el tema activo.
* `wp post list`: la página y la entrada que crea el script.

![06_wordpress_config](evidencias/06_wordpress_config.png)

**Captura de pantalla donde se puede ver la configuración de WordPress, el título, el tema y el contenido**

## 8. Capa 2: servidores web

Los dos servidores web son iguales: montan WordPress por NFS al arrancar.

### 8.1 Script `web.sh`

Creo el script `provision/web.sh`, el mismo para los dos:

````bash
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
````

__Explicación:__

* **Paso 1:** instala Nginx, el cliente NFS (`nfs-common`), `curl` y `ufw`.
* **Paso 2:** montaje de WordPress:
  * Añade la carpeta a `/etc/fstab` para montarla al arrancar, sin duplicar la línea.
  * `ro`: solo lectura, igual que la exportación.
  * `nfsvers=4.2`: NFS versión 4, que solo usa el puerto 2049.
  * `nosuid`, `nodev` y `noexec`: ignora los permisos especiales, los dispositivos y los programas de la carpeta.
  * `_netdev`: espera a que haya red para montar.
  * `RequiresMountsFor`: Nginx no arranca hasta que la carpeta está montada.
* **Paso 3:** sitio de Nginx:
  * `server_tokens off`: Nginx no muestra su versión.
  * `root`: la carpeta montada por NFS.
  * `set_real_ip_from` y `real_ip_header`: toma la IP del visitante de `X-Forwarded-For`, solo si la petición viene del balanceador. Así aparece en los logs y la recibe el plugin que limita los inicios de sesión.
  * `add_header X-Servidor ... always`: cabecera con el nombre del servidor en cada respuesta, también en las de error. El script pone el nombre con `$(hostname)`, porque `$hostname` de Nginx lo pasa a minúsculas.
  * `absolute_redirect off`: al pedir una carpeta sin la barra final (`/wp-admin`), Nginx redirige de forma relativa. Si no, usaría su propio puerto (80) y se perdería el `8443`.
  * `try_files`: si el fichero no existe, responde `index.php`, necesario para los enlaces permanentes.
  * `location ~* /wp-content/uploads/.*\.php$`: no ejecuta PHP en la carpeta de subidas.
  * `location ~* /(readme|license...)`: responde con un error 404 a los ficheros informativos.
  * `fastcgi_pass 192.168.10.20:9000`: envía el código PHP a PHP-FPM.
  * `location ~ /\.`: impide descargar ficheros ocultos.
* **Paso 4:** cortafuegos. El puerto 80 solo se abre al balanceador.
* **Pasos 5 y 6:** muestran el montaje y comprueban que el servidor responde.

### 8.2 Ejecución del script

Vagrant lo ejecuta en los dos servidores después del NFS. Para lanzarlo de nuevo:

````pwsh
vagrant provision serverweb1Cesar --provision-with web
vagrant provision serverweb2Cesar --provision-with web
````

__Explicación:__ al terminar muestra `Servidor web serverweb1Cesar preparado` (o `serverweb2Cesar`).

### 8.3 Comprobación del montaje

En cada servidor web (`vagrant ssh serverweb1Cesar` y `vagrant ssh serverweb2Cesar`):

````bash
df -h
findmnt /var/www/wordpress
grep wordpress /etc/fstab
sudo nginx -t
````

__Explicación:__

* `df -h`: aparece `192.168.10.20:/var/www/wordpress` montado en `/var/www/wordpress`.
* `findmnt`: tipo `nfs4` y opciones `ro`, `nosuid`, `nodev` y `noexec`.
* `grep`: la línea de `/etc/fstab`.
* `nginx -t`: la configuración de Nginx es correcta.

![07_web_montaje](evidencias/07_web_montaje.png)

**Captura de pantalla donde se puede ver la carpeta de WordPress montada por NFS en los dos servidores web**

## 9. Capa 1: balanceador de carga

El balanceador es un **proxy inverso**: recibe la petición del cliente, la reenvía a uno de los servidores web y devuelve la respuesta. El usuario solo sabe su dirección, y los servidores web quedan ocultos en la red interna.

### 9.1 Script `balanceador.sh`

Creo el script `provision/balanceador.sh`:

````bash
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
````

__Explicación:__

* **Paso 1:** instala Nginx, OpenSSL y `ufw`.
* **Paso 2:** genera un certificado autofirmado para `localhost` y `127.0.0.1`, para cifrar el tráfico con el anfitrión. Solo se genera si no existe, y la clave solo la lee `root`.
* **Paso 3:** configuración del balanceo:
  * `log_format balanceo`: además de la petición, guarda el servidor web elegido (`$upstream_addr`), su cabecera `X-Servidor` y el tiempo de respuesta.
  * `upstream servidores_web`: los dos servidores web, por turnos (*round robin*).
  * `max_fails=3 fail_timeout=10s`: tras 3 fallos, aparta el servidor 10 segundos.
  * Bloque `server` del puerto 80: redirige a `https://localhost:8443`.
  * Bloque `server` del puerto 443: HTTPS con HTTP/2 y TLS 1.2 y 1.3.
  * `access_log /var/log/nginx/access.log balanceo`: el log con el servidor elegido.
  * `add_header`: cabeceras de seguridad que impiden cargar la web dentro de otra (`X-Frame-Options`), adivinar el tipo de los ficheros (`X-Content-Type-Options`) y enviar la dirección completa a otras webs (`Referrer-Policy`).
  * `proxy_pass`: envía la petición al grupo de servidores web.
  * `proxy_set_header Host $http_host`: pasa el nombre **con su puerto** (`localhost:8443`). Con `$host`, como en el ejemplo de clase, se pierde el puerto y WordPress no reconoce su dirección.
  * `X-Real-IP` y `X-Forwarded-For`: la IP del visitante. Uso solo `$remote_addr` para que nadie pueda inventarse otra IP.
  * `X-Forwarded-Proto`: indica a WordPress que el visitante entró por HTTPS.
  * `proxy_connect_timeout 2s` y `proxy_next_upstream`: si un servidor web no responde en 2 segundos o da error, la petición va al otro sin que el visitante lo note.
* **Paso 4:** cortafuegos. Solo abre los puertos 80 y 443.
* **Paso 5:** hace cuatro peticiones seguidas y muestra qué servidor web responde a cada una.

### 9.2 Ejecución del script

Vagrant lo ejecuta al final. Para lanzarlo de nuevo:

````pwsh
vagrant provision balanceadorCesar --provision-with balanceador
````

__Explicación:__ al terminar muestra las cabeceras `X-Servidor` de las cuatro peticiones, alternando los dos servidores web.

### 9.3 Comprobación de la redirección y del certificado

Desde el anfitrión, en PowerShell:

````pwsh
curl.exe -sSI http://localhost:8080 | findstr /B /I "HTTP Server Location"
curl.exe -skSI https://localhost:8443 | findstr /B /I "HTTP Server X-Servidor X-Frame"
````

__Explicación:__

* La primera petición responde `301 Moved Permanently` con `Location: https://localhost:8443/`.
* La segunda responde `200` por HTTPS. `-k` acepta el certificado autofirmado.
* La cabecera `Server: nginx` no muestra la versión, y aparecen `X-Servidor` y las cabeceras de seguridad.

![08_balanceador_https](evidencias/08_balanceador_https.png)

**Captura de pantalla donde se puede ver la redirección a HTTPS y las cabeceras de la respuesta**

## 10. Cortafuegos

Cada máquina tiene `ufw`, que deniega por defecto todo lo que entra y solo permite lo imprescindible. Así, aunque todas estén en la misma red interna, cada capa solo habla con la siguiente.

| Máquina | Puerto | Origen permitido | Servicio |
| :--- | :--- | :--- | :--- |
| Todas | 22/tcp | `10.0.2.2` | SSH de Vagrant |
| `balanceadorCesar` | 80/tcp y 443/tcp | Cualquiera | HTTP y HTTPS |
| `serverweb1Cesar` y `serverweb2Cesar` | 80/tcp | `192.168.10.10` (balanceador) | HTTP |
| `serverNFSCesar` | 2049/tcp | `192.168.10.11` y `.12` (servidores web) | NFS |
| `serverNFSCesar` | 9000/tcp | `192.168.10.11` y `.12` (servidores web) | PHP-FPM |
| `proxyBBDDCesar` | 3306/tcp | `192.168.10.20` (serverNFS) | MariaDB a través de HAProxy |
| Nodos del clúster | 3306/tcp | `192.168.10.0/24` (red interna) | MariaDB |
| Nodos del clúster | 4567/tcp y udp, 4568/tcp y 4444/tcp | Los otros dos nodos | Galera |

En los nodos, el puerto 3306 está abierto a toda la red interna y es MariaDB quien decide quién entra: el usuario de WordPress solo existe para la IP de HAProxy. El `ping` está permitido en todas las máquinas, como trae `ufw` por defecto.

Compruebo las reglas de todas las máquinas desde el anfitrión:

````pwsh
$maquinas = "balanceadorCesar", "serverweb1Cesar", "serverweb2Cesar", "serverNFSCesar", "proxyBBDDCesar", "serverdatosCesar", "serverdatos2Cesar", "serverdatos3Cesar"
foreach ($m in $maquinas) { vagrant ssh $m -c "echo == `$(hostname); sudo ufw status" }
````

__Explicación:__ en cada máquina se ejecuta `hostname` y `ufw status`. Todas tienen el cortafuegos activo con las reglas de la tabla.

![09_cortafuegos](evidencias/09_cortafuegos.png)

**Captura de pantalla donde se pueden ver las reglas del cortafuegos del balanceador, los servidores web, el servidor NFS y HAProxy**

![09_cortafuegos_2](evidencias/09_cortafuegos_2.png)

**Captura de pantalla donde se pueden ver las reglas del cortafuegos de los tres nodos del clúster**

## 11. Comprobación del funcionamiento

Hago las comprobaciones en el mismo orden que en el screencast.

### 11.1 Estado de las máquinas y puertos mapeados

Con `vagrant status` y `vagrant port` (apartado 2.2) compruebo que las ocho máquinas están en marcha y que solo el balanceador está expuesto.

### 11.2 Ping entre todas las máquinas

Desde el anfitrión, cada máquina hace un `ping` a todas las demás:

````pwsh
$maquinas = "balanceadorCesar", "serverweb1Cesar", "serverweb2Cesar", "serverNFSCesar", "proxyBBDDCesar", "serverdatosCesar", "serverdatos2Cesar", "serverdatos3Cesar"
foreach ($m in $maquinas) { vagrant ssh $m -c 'printf "%-18s" $(hostname); for ip in 10 11 12 20 30 31 32 33; do ping -c 1 -W 1 192.168.10.$ip > /dev/null && printf ".%s OK  " $ip || printf ".%s FALLO  " $ip; done; echo' }
````

__Explicación:__ cada máquina hace un `ping` a las ocho IP de la red interna y muestra el resultado en una línea. Todas responden `OK`.

![10_ping](evidencias/10_ping.png)

**Captura de pantalla donde se puede ver que todas las máquinas se comunican entre sí**

### 11.3 Sistemas de archivos montados en los servidores web

````pwsh
vagrant ssh serverweb1Cesar -c "hostname; df -h"
vagrant ssh serverweb2Cesar -c "hostname; df -h"
````

__Explicación:__ en los dos servidores web aparece `192.168.10.20:/var/www/wordpress` montado en `/var/www/wordpress`.

### 11.4 PHP-FPM escuchando por TCP

````pwsh
vagrant ssh serverNFSCesar -c "sudo ss -tlnp"
````

__Explicación:__ `php-fpm8.2` escucha en `192.168.10.20:9000`.

### 11.5 Estado del clúster

En los tres nodos ejecuto la consulta del apartado 5.3: el tamaño es 3, el estado es `Primary` y cada nodo está `Synced`.

### 11.6 Acceso a la base de datos a través de HAProxy

Desde `serverNFSCesar` me conecto varias veces a HAProxy, preguntando a qué nodo llego, y después directamente a un nodo:

````pwsh
vagrant ssh serverNFSCesar -c 'set -a; . <(tr -d ''\r'' < /vagrant/.env); set +a; export MYSQL_PWD="$DB_PASS"; for i in 1 2 3 4 5 6; do mariadb -h 192.168.10.30 -u wp_usuario -N -e "SELECT @@hostname;"; done; echo; mariadb -h 192.168.10.31 -u wp_usuario -e "SELECT 1;"'
````

__Explicación:__

* `set -a; . <(tr -d '\r' < /vagrant/.env); set +a`: carga las variables de `.env`.
* `MYSQL_PWD`: la contraseña no aparece en la orden ni en pantalla.
* Las seis conexiones a HAProxy (`192.168.10.30`) se reparten por turnos entre los tres nodos (`@@hostname`).
* La conexión directa al primer nodo (`192.168.10.31`) da el error `1130 - Host '192.168.10.20' is not allowed to connect`, porque el usuario de WordPress solo puede entrar desde HAProxy.
* Antes aparece `ERROR 2002 ... TLS handshake`, porque el servidor corta la conexión al ver que la IP no tiene permiso. Lo importante es el código `1130`.

![11_haproxy_reparto](evidencias/11_haproxy_reparto.png)

**Captura de pantalla donde se puede ver cómo HAProxy reparte las conexiones y el acceso denegado a un nodo**

### 11.7 Acceso a WordPress desde el anfitrión

Abro `http://localhost:8080`, que me lleva a `https://localhost:8443`. Como el certificado es autofirmado, acepto el aviso del navegador.

__Explicación:__ veo el título con mi nombre, el tema Astra, la página *Quiénes somos* y la entrada *WordPress en alta disponibilidad*.

![12_wordpress_navegador](evidencias/12_wordpress_navegador.png)

**Captura de pantalla donde se puede ver WordPress en el navegador del anfitrión con mi nombre en el título**

### 11.8 Reparto de las peticiones entre los servidores web

Desde el anfitrión hago seis peticiones seguidas y muestro la cabecera `X-Servidor` de cada respuesta:

````pwsh
1..6 | ForEach-Object { curl.exe -skI https://localhost:8443/ | Select-String "X-Servidor" }
````

__Explicación:__ las respuestas se alternan entre `serverweb1Cesar` y `serverweb2Cesar`.

![13_balanceo_cabeceras](evidencias/13_balanceo_cabeceras.png)

**Captura de pantalla donde se puede ver que responden los dos servidores web**

Después miro el log del balanceador y el de un servidor web:

````pwsh
vagrant ssh balanceadorCesar -c "sudo tail -n 6 /var/log/nginx/access.log"
vagrant ssh serverweb1Cesar -c "sudo tail -n 3 /var/log/nginx/access.log"
````

__Explicación:__

* En el log del balanceador, cada línea indica el servidor elegido, por ejemplo `servidor=192.168.10.11:80 (serverweb1Cesar)`.
* En el log del servidor web aparece la IP del visitante, `10.0.2.2` (el anfitrión visto desde la red NAT), y no la del balanceador.

![14_logs_balanceador_web](evidencias/14_logs_balanceador_web.png)

**Captura de pantalla donde se pueden ver el log del balanceador con el servidor elegido y el log de un servidor web con la IP del visitante**

### 11.9 Imagen subida en los dos servidores web

Entro en el panel (`https://localhost:8443/wp-admin/`) y subo una imagen en **Medios → Añadir nueva**. Después compruebo que está en los dos servidores web:

````pwsh
vagrant ssh serverweb1Cesar -c "hostname; find /var/www/wordpress/wp-content/uploads -type f -mmin -10"
vagrant ssh serverweb2Cesar -c "hostname; find /var/www/wordpress/wp-content/uploads -type f -mmin -10"
````

__Explicación:__ `find -mmin -10` muestra los ficheros de los últimos 10 minutos. Los dos servidores ven la imagen y sus copias de distintos tamaños, aunque solo se guardó una vez, en `serverNFSCesar`.

![15_imagen_dos_servidores](evidencias/15_imagen_dos_servidores.png)

**Captura de pantalla donde se puede ver la imagen subida en los dos servidores web**

### 11.10 Caída de un servidor web

Apago `serverweb1Cesar` y vuelvo a hacer peticiones:

````pwsh
vagrant halt serverweb1Cesar
1..4 | ForEach-Object { curl.exe -skI https://localhost:8443/ | Select-String "HTTP/", "X-Servidor" }
````

__Explicación:__ todas las respuestas son `200` y las da `serverweb2Cesar`. Algunas tardan unos 2 segundos más, hasta que el balanceador aparta a `serverweb1Cesar`.

![16_caida_serverweb1](evidencias/16_caida_serverweb1.png)

**Captura de pantalla donde se puede ver que WordPress sigue funcionando con serverweb1 apagado**

Vuelvo a arrancarlo y repito las peticiones:

````pwsh
vagrant up serverweb1Cesar
1..4 | ForEach-Object { curl.exe -skI https://localhost:8443/ | Select-String "HTTP/", "X-Servidor" }
````

__Explicación:__ `serverweb1Cesar` monta la carpeta al arrancar y, tras los 10 segundos de `fail_timeout`, vuelve a recibir peticiones.

![17_vuelta_serverweb1](evidencias/17_vuelta_serverweb1.png)

**Captura de pantalla donde se puede ver que serverweb1 vuelve a recibir peticiones**

### 11.11 Entrada nueva en los tres nodos

Publico una entrada nueva desde el panel (**Entradas → Añadir nueva**). Después, en cada nodo del clúster:

````bash
sudo mariadb wordpress -e "SELECT ID, post_title, post_date FROM wp_posts WHERE post_type = 'post' AND post_status = 'publish';"
````

__Explicación:__ la entrada nueva aparece en los tres nodos, aunque WordPress solo la escribió en uno.

![18_entrada_tres_nodos](evidencias/18_entrada_tres_nodos.png)

**Captura de pantalla donde se puede ver la entrada nueva en los tres nodos del clúster**

### 11.12 Caída de un nodo del clúster

Apago un nodo:

````pwsh
vagrant halt serverdatos2Cesar
````

En otro nodo (`vagrant ssh serverdatosCesar`) compruebo el clúster:

````bash
sudo mariadb -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size', 'wsrep_cluster_status');"
````

__Explicación:__ el clúster baja a 2 nodos y sigue en `Primary`, porque dos de tres son mayoría. HAProxy deja de usar `serverdatos2Cesar`, WordPress sigue funcionando y publico otra entrada.

![19_caida_nodo](evidencias/19_caida_nodo.png)

**Captura de pantalla donde se puede ver el clúster con dos nodos y WordPress funcionando**

Vuelvo a arrancar el nodo:

````pwsh
vagrant up serverdatos2Cesar
````

Entro en él (`vagrant ssh serverdatos2Cesar`) y compruebo:

````bash
sudo mariadb -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size', 'wsrep_local_state_comment');"
sudo mariadb wordpress -e "SELECT ID, post_title, post_date FROM wp_posts WHERE post_type = 'post' AND post_status = 'publish';"
````

__Explicación:__ el nodo vuelve solo al clúster y recibe lo que le falta (IST). El tamaño es 3, está `Synced` y tiene la entrada nueva.

![20_vuelta_nodo](evidencias/20_vuelta_nodo.png)

**Captura de pantalla donde se puede ver que el nodo ha vuelto al clúster y tiene la entrada nueva**

## 12. Cómo volver a arrancar el clúster Galera

Si apago todas las máquinas y las vuelvo a arrancar, el clúster no arranca solo: cada nodo espera a unirse a los otros y WordPress da un error de base de datos. Hay que crear el clúster desde el nodo con los datos más recientes.

### 12.1 Buscar el nodo con los datos más recientes

Galera guarda el estado de cada nodo en `/var/lib/mysql/grastate.dat`. Lo miro en los tres nodos:

````pwsh
vagrant ssh serverdatosCesar -c "sudo cat /var/lib/mysql/grastate.dat"
vagrant ssh serverdatos2Cesar -c "sudo cat /var/lib/mysql/grastate.dat"
vagrant ssh serverdatos3Cesar -c "sudo cat /var/lib/mysql/grastate.dat"
````

__Explicación:__

* `safe_to_bootstrap: 1`: fue el último nodo en apagarse, así que es el que crea el clúster.
* `seqno`: número de la última transacción que tiene el nodo.
* Si se apagaron de golpe, puede que ningún nodo tenga `safe_to_bootstrap: 1`. Entonces ejecuto `sudo galera_recovery` en cada nodo, elijo el que muestre el número más alto al final (`...:número`) y cambio su `grastate.dat`:

````bash
sudo sed -i 's/^safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat
````

### 12.2 Crear el clúster y unir los demás nodos

En el nodo elegido (en mi caso, `serverdatosCesar`):

````bash
sudo systemctl stop mariadb
sudo galera_new_cluster
````

En los otros dos nodos, uno detrás de otro:

````bash
sudo systemctl restart mariadb
````

Y compruebo el clúster en cualquiera de ellos:

````bash
sudo mariadb -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size', 'wsrep_cluster_status', 'wsrep_local_state_comment');"
````

__Explicación:__

* `systemctl stop mariadb`: MariaDB se queda intentando unirse a un clúster que no existe, así que lo paro.
* `galera_new_cluster`: crea un clúster nuevo con este nodo. Solo se hace en un nodo; si no, habría dos clústeres.
* `systemctl restart mariadb`: los otros nodos arrancan normalmente y se unen al clúster.
* El tamaño vuelve a ser 3 y WordPress funciona otra vez sin tocar nada más.

También puedo volver a aprovisionar el primer nodo, si es el que tiene `safe_to_bootstrap: 1`:

````pwsh
vagrant provision serverdatosCesar --provision-with bbdd
````

![21_reinicio_cluster](evidencias/21_reinicio_cluster.png)

**Captura de pantalla donde se puede ver el estado de los nodos y el clúster arrancado de nuevo**

## Screencast

En el siguiente vídeo se aprecia el funcionamiento de la aplicación desplegada:

[Screencast de demostración](screencast/Screencast_Alta_Disponibilidad_CesarBlancoSalguero.mp4)

## Incidencias

* **Escritura con `root_squash`:** los servidores web no pueden escribir en la carpeta de WordPress. Como quien escribe es PHP-FPM, en `serverNFSCesar`, instalo WordPress allí como `www-data` y exporto la carpeta en solo lectura.
* **El puerto en la dirección del sitio:** con `proxy_set_header Host $host`, como en el ejemplo de clase, se perdía el `8443` y WordPress no reconocía su dirección. Usé `$http_host`.
* **Tareas programadas de WordPress:** WordPress no puede llamar a su propia dirección desde `serverNFSCesar`. Las desactivé (`DISABLE_WP_CRON`) y las lanzo con `cron`.
* **El nombre del servidor en minúsculas:** con la variable `$hostname` de Nginx, la cabecera llegaba como `serverweb1cesar`. Lo solucioné escribiendo en la configuración el nombre que devuelve `hostname`.
* **Redirección de `/wp-admin` sin la barra final:** Nginx redirigía a `/wp-admin/` con su propio puerto (80) y se perdía el `8443`. Lo solucioné con `absolute_redirect off`.
* **Vagrant cortaba la conexión SSH:** en el primer `vagrant up`, `serverdatos2Cesar` falló dos veces con `Broken pipe (Errno::EPIPE)` al reconectar tras cambiar la clave SSH. No era un fallo de los scripts: volví a lanzar `vagrant up` y a la tercera se creó.

## Bibliografía

* [Documentación de Vagrant](https://developer.hashicorp.com/vagrant/docs) y [red interna con VirtualBox](https://developer.hashicorp.com/vagrant/docs/providers/virtualbox/networking)
* [Box `debian/bookworm64`](https://portal.cloud.hashicorp.com/vagrant/discover/debian/bookworm64)
* Apuntes de la unidad 3, parte 2, *Alta disponibilidad para WordPress*, de Implantación de Aplicaciones Web.
* Apuntes *Balanceador Galera HAProxy*, de Implantación de Aplicaciones Web.
* José Juan Sánchez Hernández, [Implantación de Aplicaciones Web](https://josejuansanchez.org/iaw/): práctica *Implantación de WordPress en AWS utilizando una arquitectura de tres niveles*.
* José Domingo Muñoz, [Galera MariaDB](https://www.josedomingo.org/pledin/2022/02/galera-mariadb/) (2022).
* [MariaDB: What is MariaDB Galera Cluster?](https://mariadb.com/kb/en/what-is-mariadb-galera-cluster/)
* [MariaDB: Getting Started with MariaDB Galera Cluster](https://mariadb.com/kb/en/getting-started-with-mariadb-galera-cluster/) (arranque y recuperación del clúster)
* [Documentación de HAProxy](https://docs.haproxy.org/)
* [Nginx: HTTP Load Balancing](https://docs.nginx.com/nginx/admin-guide/load-balancer/http-load-balancer/)
* [Nginx: módulo `ngx_http_realip_module`](https://nginx.org/en/docs/http/ngx_http_realip_module.html)
* [Ubuntu Server: Network File System (NFS)](https://documentation.ubuntu.com/server/how-to/networking/install-nfs/)
* [DigitalOcean: How To Set Up an NFS Mount on Ubuntu 20.04](https://www.digitalocean.com/community/tutorials/how-to-set-up-an-nfs-mount-on-ubuntu-20-04)
* [Documentación de PHP-FPM](https://www.php.net/manual/es/install.fpm.configuration.php)
* [Documentación oficial de WP-CLI](https://wp-cli.org/es/)
* [WordPress: administración con HTTPS detrás de un proxy inverso](https://developer.wordpress.org/advanced-administration/security/https/)
* [WordPress: refuerzo de la seguridad (*Hardening*)](https://developer.wordpress.org/advanced-administration/security/hardening/)
* [Plugin Limit Login Attempts Reloaded](https://es.wordpress.org/plugins/limit-login-attempts-reloaded/)
