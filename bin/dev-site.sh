#!/usr/bin/env bash
#
# Throwaway WordPress site in Docker for developing and checking this plugin.
#
#   bin/dev-site.sh up       start MySQL + WordPress, install WordPress, deploy and activate the plugin
#   bin/dev-site.sh deploy   copy the working tree into the site again (bin/deploy.sh)
#   bin/dev-site.sh check    run the smoke tests and Plugin Check against the running site
#   bin/dev-site.sh wp ...   run a WP-CLI command against the site
#   bin/dev-site.sh status   show the containers, volumes and network this script created
#   bin/dev-site.sh down     remove the containers, volumes and network (images are kept)
#   bin/dev-site.sh clean    down, then also remove the local state directory
#
# The site listens on 127.0.0.1 only. Everything created is labelled so that
# "down" removes exactly what "up" made and nothing else.
#
set -euo pipefail

SLUG="takumi-private-gate"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="${XDG_STATE_HOME:-${HOME}/.local/state}/${SLUG}-dev-site"
PORT="${PRVGATE_DEV_PORT:-18080}"
URL="http://127.0.0.1:${PORT}"

LABEL="moriyama.test=${SLUG}"
NET="tpg-dev-net"
DB="tpg-dev-db"
WP="tpg-dev-wp"
DB_VOL="tpg-dev-db-data"
WP_VOL="tpg-dev-wp-html"

DB_IMAGE="mysql:8.0"
WP_IMAGE="wordpress:php8.3-apache"
CLI_IMAGE="wordpress:cli-php8.3"

PLUGIN_SRC="${STATE}/plugins"
PLUGIN_DST="/var/www/html/wp-content/plugins/${SLUG}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

secret() {
	local file="${STATE}/$1"
	if [[ ! -s "${file}" ]]; then
		head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24 > "${file}"
		chmod 600 "${file}"
	fi
	cat "${file}"
}

db_env() {
	printf -- '-e\nWORDPRESS_DB_HOST=%s\n-e\nWORDPRESS_DB_NAME=wordpress\n-e\nWORDPRESS_DB_USER=wp\n-e\nWORDPRESS_DB_PASSWORD=%s\n' \
		"${DB}" "$(secret db-password)"
}

wp_cli() {
	local -a env
	mapfile -t env < <(db_env)
	docker run --rm -i \
		--label "${LABEL}" \
		--network "${NET}" \
		--volumes-from "${WP}" \
		--user 33:33 \
		--cap-drop ALL \
		--security-opt no-new-privileges \
		--pids-limit 256 \
		--memory 512m \
		-e HOME=/tmp \
		"${env[@]}" \
		"${CLI_IMAGE}" wp "$@"
}

deploy() {
	PRVGATE_WP_PLUGINS="${PLUGIN_SRC}" "${ROOT}/bin/deploy.sh"
}

wait_for_db() {
	local i
	for i in $(seq 1 60); do
		if docker exec "${DB}" mysqladmin ping -h 127.0.0.1 -uwp -p"$(secret db-password)" --silent >/dev/null 2>&1; then
			return 0
		fi
		sleep 2
	done
	die "MySQL did not become ready; see: docker logs ${DB}"
}

cmd_up() {
	mkdir -p "${STATE}" "${PLUGIN_SRC}"
	chmod 700 "${STATE}"
	deploy

	docker network inspect "${NET}" >/dev/null 2>&1 || docker network create --label "${LABEL}" "${NET}" >/dev/null
	docker volume inspect "${DB_VOL}" >/dev/null 2>&1 || docker volume create --label "${LABEL}" "${DB_VOL}" >/dev/null
	docker volume inspect "${WP_VOL}" >/dev/null 2>&1 || docker volume create --label "${LABEL}" "${WP_VOL}" >/dev/null

	if ! docker container inspect "${DB}" >/dev/null 2>&1; then
		log "Starting MySQL"
		docker run -d --name "${DB}" \
			--label "${LABEL}" \
			--network "${NET}" \
			-v "${DB_VOL}:/var/lib/mysql" \
			--cap-drop ALL \
			--cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_OVERRIDE --cap-add FOWNER \
			--security-opt no-new-privileges \
			--pids-limit 512 \
			--memory 1g \
			-e MYSQL_RANDOM_ROOT_PASSWORD=yes \
			-e MYSQL_DATABASE=wordpress \
			-e MYSQL_USER=wp \
			-e MYSQL_PASSWORD="$(secret db-password)" \
			"${DB_IMAGE}" >/dev/null
	fi
	wait_for_db

	if ! docker container inspect "${WP}" >/dev/null 2>&1; then
		log "Starting WordPress on ${URL}"
		local -a env
		mapfile -t env < <(db_env)
		docker run -d --name "${WP}" \
			--label "${LABEL}" \
			--network "${NET}" \
			-p "127.0.0.1:${PORT}:80" \
			-v "${WP_VOL}:/var/www/html" \
			-v "${PLUGIN_SRC}/${SLUG}:${PLUGIN_DST}:ro" \
			--cap-drop ALL \
			--cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_OVERRIDE --cap-add FOWNER \
			--cap-add NET_BIND_SERVICE --cap-add KILL \
			--security-opt no-new-privileges \
			--pids-limit 512 \
			--memory 1g \
			"${env[@]}" \
			-e WORDPRESS_DEBUG=1 \
			-e WORDPRESS_CONFIG_EXTRA="define( 'WP_DEBUG_LOG', true ); define( 'WP_DEBUG_DISPLAY', false ); define( 'WP_ENVIRONMENT_TYPE', 'local' );" \
			"${WP_IMAGE}" >/dev/null
	fi

	local i
	for i in $(seq 1 60); do
		docker exec "${WP}" test -f /var/www/html/wp-config.php 2>/dev/null && break
		sleep 1
	done

	if ! wp_cli core is-installed >/dev/null 2>&1; then
		log "Installing WordPress"
		wp_cli core install \
			--url="${URL}" \
			--title="Private Gate dev" \
			--admin_user=admin \
			--admin_password="$(secret admin-password)" \
			--admin_email=admin@example.com \
			--skip-email >/dev/null
		wp_cli rewrite structure '/%postname%/' >/dev/null
	fi

	wp_cli plugin activate "${SLUG}" >/dev/null
	log "Ready: ${URL}/wp-admin/  (user: admin, password in ${STATE}/admin-password)"
}

# --- smoke tests -------------------------------------------------------------

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
ng()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }

http_code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

login() {
	# $1 user, $2 password, $3 cookie jar. Prints the HTTP status of the login POST.
	curl -s -o /dev/null -w '%{http_code}' -c "$3" -b "$3" \
		-b 'wordpress_test_cookie=WP%20Cookie%20check' \
		--data-urlencode "log=$1" --data-urlencode "pwd=$2" \
		--data-urlencode 'wp-submit=Log In' --data-urlencode "redirect_to=${URL}/wp-admin/" \
		--data-urlencode 'testcookie=1' \
		"${URL}/wp-login.php"
}

xmlrpc_users_blogs() {
	curl -s -H 'Content-Type: text/xml' --data-binary @- "${URL}/xmlrpc.php" <<EOF
<?xml version="1.0"?>
<methodCall><methodName>wp.getUsersBlogs</methodName><params>
<param><value><string>$1</string></value></param>
<param><value><string>$2</string></value></param>
</params></methodCall>
EOF
}

cmd_check() {
	docker container inspect "${WP}" >/dev/null 2>&1 || die "the site is not running; run: bin/dev-site.sh up"
	local tmp admin_pw user_pw app_pw code body jar location
	tmp="$(mktemp -d)"
	trap 'rm -rf "${tmp}"' RETURN
	admin_pw="$(secret admin-password)"
	user_pw="$(secret tester-password)"

	# Start every run from a clean lockout state and the default settings.
	wp_cli option update prvgate_max_attempts 5 >/dev/null
	wp_cli option update prvgate_lockout_duration 30 >/dev/null
	wp_cli option update prvgate_ip_whitelist '' >/dev/null
	wp_cli eval 'global $wpdb; $wpdb->query( "DELETE FROM {$wpdb->options} WHERE option_name LIKE \"prvgate\\_lockout\\_ip\\_%\" OR option_name LIKE \"prvgate\\_attempts\\_%\"" );' >/dev/null
	wp_cli user get tester >/dev/null 2>&1 || wp_cli user create tester tester@example.com --role=subscriber --user_pass="${user_pw}" >/dev/null
	wp_cli user update tester --user_pass="${user_pw}" --skip-email >/dev/null
	docker exec "${WP}" sh -c ': > /var/www/html/wp-content/debug.log; chown www-data:www-data /var/www/html/wp-content/debug.log'

	echo "Front end"
	location="$(curl -s -o /dev/null -w '%{redirect_url}' "${URL}/")"
	if [[ "${location}" == *"/wp-login.php"* ]]; then ok "anonymous visitor is sent to wp-login.php"; else ng "anonymous visitor redirect: '${location}'"; fi
	code="$(http_code "${URL}/wp-login.php")"
	[[ "${code}" == 200 ]] && ok "wp-login.php itself stays reachable" || ng "wp-login.php returned ${code}"

	echo "REST API"
	code="$(http_code "${URL}/wp-json/wp/v2/posts")"
	[[ "${code}" == 401 ]] && ok "anonymous /wp/v2/posts is 401" || ng "anonymous /wp/v2/posts returned ${code}"
	code="$(http_code "${URL}/wp-json/wp/v2/users")"
	[[ "${code}" == 401 ]] && ok "anonymous /wp/v2/users is 401" || ng "anonymous /wp/v2/users returned ${code}"
	app_pw="$(wp_cli user application-password create admin "dev-site check $(date +%s)" --porcelain 2>/dev/null)"
	code="$(http_code -u "admin:${app_pw}" "${URL}/wp-json/wp/v2/users/me")"
	[[ "${code}" == 200 ]] && ok "an application password still reaches the REST API" || ng "authenticated /wp/v2/users/me returned ${code}"

	echo "XML-RPC"
	body="$(xmlrpc_users_blogs admin "${admin_pw}")"
	if [[ "${body}" == *"<name>faultCode</name>"* && "${body}" == *"<int>405</int>"* ]]; then
		ok "authenticated method is refused with fault 405"
	else
		ng "wp.getUsersBlogs was not refused: $(printf '%s' "${body}" | tr -d '\n' | head -c 200)"
	fi
	code="$(http_code -X POST -H 'Content-Type: text/xml' --data '<?xml version="1.0"?><methodCall><methodName>system.listMethods</methodName></methodCall>' "${URL}/xmlrpc.php")"
	[[ "${code}" == 200 ]] && ok "xmlrpc.php still answers (documented behaviour)" || ng "xmlrpc.php returned ${code}"

	echo "Logged-in access"
	jar="${tmp}/admin.jar"
	code="$(login admin "${admin_pw}" "${jar}")"
	[[ "${code}" == 302 ]] && grep -q wordpress_logged_in "${jar}" && ok "admin can log in" || ng "admin login returned ${code}"
	code="$(http_code -b "${jar}" "${URL}/")"
	[[ "${code}" == 200 ]] && ok "logged-in user sees the front end" || ng "logged-in front end returned ${code}"
	body="$(curl -s -b "${jar}" "${URL}/wp-admin/admin.php?page=${SLUG}")"
	if [[ "${body}" == *"Private Gate"* && "${body}" == *"prvgate_max_attempts"* ]]; then ok "settings screen renders at admin.php?page=${SLUG}"; else ng "settings screen did not render"; fi
	if [[ "${body}" == *"toplevel_page_${SLUG}"* ]]; then ok "settings screen is a top-level menu page"; else ng "settings screen is not toplevel_page_${SLUG}"; fi
	if [[ "${body}" == *"${SLUG}-admin.css"* ]]; then ok "admin CSS is enqueued on the settings screen"; else ng "admin CSS missing on the settings screen"; fi

	echo "Login lockout (5 failures)"
	jar="${tmp}/tester.jar"
	code="$(login tester "${user_pw}" "${jar}")"
	[[ "${code}" == 302 ]] && ok "tester can log in before any failure" || ng "tester login returned ${code}"
	local n
	for n in 1 2 3 4 5; do
		rm -f "${jar}"
		login tester wrong-password "${jar}" >/dev/null
	done
	rm -f "${jar}"
	code="$(login tester "${user_pw}" "${jar}")"
	if [[ "${code}" != 302 ]] && ! grep -q wordpress_logged_in "${jar}" 2>/dev/null; then
		ok "the right password is refused after 5 failures"
	else
		ng "login still succeeded after 5 failures (HTTP ${code})"
	fi
	body="$(wp_cli eval 'global $wpdb; echo (int) $wpdb->get_var( "SELECT COUNT(*) FROM {$wpdb->options} WHERE option_name LIKE \"prvgate\\_lockout\\_ip\\_%\"" );')"
	[[ "${body}" == 1 ]] && ok "one IP is recorded as locked out" || ng "locked-out IP rows: ${body}"
	rm -f "${jar}"
	code="$(login admin "${admin_pw}" "${jar}")"
	if [[ "${code}" != 302 ]]; then ok "the lockout applies to every account from that IP"; else ng "admin could still log in from the locked-out IP"; fi
	wp_cli eval 'global $wpdb; $wpdb->query( "DELETE FROM {$wpdb->options} WHERE option_name LIKE \"prvgate\\_lockout\\_ip\\_%\" OR option_name LIKE \"prvgate\\_attempts\\_%\"" );' >/dev/null
	rm -f "${jar}"
	code="$(login admin "${admin_pw}" "${jar}")"
	[[ "${code}" == 302 ]] && ok "login works again once the lockout is cleared" || ng "login after clearing returned ${code}"

	echo "Application password lockout (5 failures)"
	for n in 1 2 3 4 5; do
		http_code -u 'admin:wrong wrong wrong wrong wrong wron' "${URL}/wp-json/wp/v2/users/me" >/dev/null
	done
	code="$(http_code -u "admin:${app_pw}" "${URL}/wp-json/wp/v2/users/me")"
	[[ "${code}" == 401 ]] && ok "the right application password is refused after 5 failures" || ng "application password still worked after 5 failures (HTTP ${code})"
	wp_cli eval 'global $wpdb; $wpdb->query( "DELETE FROM {$wpdb->options} WHERE option_name LIKE \"prvgate\\_lockout\\_ip\\_%\" OR option_name LIKE \"prvgate\\_attempts\\_%\"" );' >/dev/null
	code="$(http_code -u "admin:${app_pw}" "${URL}/wp-json/wp/v2/users/me")"
	[[ "${code}" == 200 ]] && ok "the application password works again once the lockout is cleared" || ng "application password after clearing returned ${code}"

	echo "PHP notices"
	body="$(docker exec "${WP}" cat /var/www/html/wp-content/debug.log)"
	if grep -q "${SLUG}" <<<"${body}"; then
		ng "debug.log mentions the plugin:"
		grep "${SLUG}" <<<"${body}" | head -20
	else
		ok "no notice or warning from the plugin in debug.log"
	fi

	echo "Plugin Check"
	if ! wp_cli plugin is-installed plugin-check; then
		wp_cli plugin install plugin-check >/dev/null
	fi
	wp_cli plugin activate plugin-check >/dev/null 2>&1 || true
	if body="$(wp_cli plugin check "${SLUG}" --format=table 2>&1)"; then
		if grep -qP '\tERROR\t' <<<"${body}"; then
			ng "Plugin Check reported errors:"
			printf '%s\n' "${body}"
		else
			ok "Plugin Check found no errors"
			[[ -n "${body}" && "${body}" != *"Success: Checks complete. No errors found."* ]] && printf '%s\n' "${body}"
		fi
	else
		ng "Plugin Check failed to run:"
		printf '%s\n' "${body}"
	fi
	wp_cli plugin deactivate plugin-check >/dev/null 2>&1 || true

	echo
	echo "passed ${PASS}, failed ${FAIL}"
	[[ "${FAIL}" == 0 ]]
}

cmd_status() {
	docker ps -a --filter "label=${LABEL}" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
	docker volume ls --filter "label=${LABEL}" --format '{{.Name}}'
	docker network ls --filter "label=${LABEL}" --format '{{.Name}}'
}

cmd_down() {
	local ids
	ids="$(docker ps -aq --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker rm -f ${ids} >/dev/null
	ids="$(docker volume ls -q --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker volume rm ${ids} >/dev/null
	ids="$(docker network ls -q --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker network rm ${ids} >/dev/null
	log "Removed the dev site (images are kept)"
}

case "${1:-}" in
	up) cmd_up ;;
	deploy) deploy ;;
	check) cmd_check ;;
	wp) shift; wp_cli "$@" ;;
	status) cmd_status ;;
	down) cmd_down ;;
	clean) cmd_down; rm -rf "${STATE}"; log "Removed ${STATE}" ;;
	*) sed -n '3,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
