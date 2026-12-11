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
