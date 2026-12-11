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
