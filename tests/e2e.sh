#!/usr/bin/env bash
#
# End-to-end test against real Dokploy in a throwaway host.
#
# The host is one privileged container with its own Docker daemon. First it gets
# Dokploy the way it was installed in December 2025: every check has to report its
# problem, then the test applies the fix (the printed command where there is one),
# and the check has to turn ok. After that the host is wiped and gets the current
# installer.
#
#   tests/e2e.sh              needs Docker and about 12 GB of disk, takes about 12 minutes
#
# Environment:
#   DIND=docker:29-dind       Docker version of the host (default: the one of the installer)
#   E2E_KEEP=1                leave the host running at the end
#   E2E_REUSE=1               continue with the host that E2E_KEEP=1 left
#   E2E_PREFIX, E2E_NETWORK   name and Docker network of the host
#   E2E_DOCKERD_ARGS          more arguments for dockerd, for example a registry mirror
#   E2E_OFFLINE=1             the host has no internet access, only a registry mirror
#   E2E_ONLY="perms ports"    run only these tests on the old install

# shellcheck disable=SC2016 # commands in single quotes are expanded in the host

set -u
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

DIND=${DIND:-docker:28.5.0-dind}
HOST=${E2E_PREFIX:-dokploy-doctor-e2e}
OLD_VERSION=v0.26.5
NEW_VERSION=v0.32.0
# https://dokploy.com/install.sh and /security/*.sh are files of this repository.
WEBSITE=https://raw.githubusercontent.com/Dokploy/website
OLD_INSTALLER=$WEBSITE/266a0edc4e8f352a0b6a8ba6d1a843d58b7d1d1f/apps/website/public/install.sh
CURRENT=$WEBSITE/e46571f95d618fe1426d08bdbc0919bc5b3ee5bf/apps/website/public
PANEL=http://127.0.0.1:3000
PASSWORD=Test-Passw0rd-1

PASSED=0 FAILED=0 SECONDS=0
OUT="" CODE=0

pass() {
	PASSED=$((PASSED + 1))
	printf '  pass  %s\n' "$1"
}
fail() {
	FAILED=$((FAILED + 1))
	printf '  FAIL  %s\n' "$1"
	[[ -z ${2:-} ]] || printf '        %s\n' "${2:0:3000}"
}
contains() { if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1, not found: $3" "$2"; fi; } # NAME TEXT PART
equal() { if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1, expected $2" "$3"; fi; }        # NAME EXPECTED ACTUAL
works() { if on "$2"; then pass "$1"; else fail "$1"; fi; }                                    # NAME COMMAND
section() { printf '\n[%3ss] %s\n' "$SECONDS" "$1"; }
stop() {
	printf 'STOP: %s\n' "$1"
	exit 1
}

# --- The host --------------------------------------------------------------------

on() { docker exec -i "$HOST" bash -c "umask 022; $1"; }

wait_for() { # SECONDS TEXT COMMAND
	local end=$((SECONDS + $1))
	until on "$3" >/dev/null 2>&1; do
		((SECONDS < end)) || {
			fail "waited $1 seconds for: $2"
			return 1
		}
		sleep 2
	done
}

start_dockerd() { # ARGUMENT...
	docker exec -d "$HOST" sh -c "exec dind dockerd --host=unix:///var/run/docker.sock ${E2E_DOCKERD_ARGS:-} $* >>/var/log/dockerd.log 2>&1"
	wait_for 60 "dockerd" "docker info"
}
stop_dockerd() {
	on 'kill $(cat /var/run/docker.pid); for i in $(seq 60); do [ -e /var/run/docker.pid ] || exit 0; sleep 1; done; exit 1'
}
panel_up() { wait_for 180 "Dokploy" "curl -fs -m 5 $PANEL/api/health"; }

cleanup() {
	[[ -z ${E2E_KEEP:-} ]] || return
	docker rm -f "$HOST" >/dev/null 2>&1
	docker volume rm "$HOST-disk" >/dev/null 2>&1
}

create_host() {
	section "Host with ${DIND}"
	docker build -q -t "$HOST" --build-arg DIND="$DIND" --build-arg DEBIAN="dokploy/dokploy:$NEW_VERSION" host || stop "the image was not built"
	docker rm -f "$HOST" >/dev/null 2>&1
	docker volume rm "$HOST-disk" >/dev/null 2>&1
	docker run -d --name "$HOST" --hostname server --privileged --cgroupns host \
		${E2E_NETWORK:+--network "$E2E_NETWORK"} -v "$HOST-disk:/disk" "$HOST" >/dev/null || stop "the host did not start"
	# Docker gets a disk of its own, so that the test can fill it.
	on 'truncate -s 12G /disk/docker.img && mkfs.ext4 -q /disk/docker.img && mkdir -p /var/lib/docker &&
		mount -o loop /disk/docker.img /var/lib/docker' || stop "no disk for Docker"
	if [[ -n ${E2E_OFFLINE:-} ]]; then
		on 'ip addr add 208.67.222.222/32 dev lo'
		docker cp -q host/fake-myip.js "$HOST:/root/"
		docker exec -d "$HOST" node /root/fake-myip.js
	fi
	on 'rm -f /.dockerenv' # the installers refuse to run in a container
	docker cp -q host/totp.js "$HOST:/root/"
	curl -fsSL "$OLD_INSTALLER" | on 'cat >/root/install-old.sh' || stop "download failed"
	curl -fsSL "$CURRENT/install.sh" | on 'cat >/root/install.sh' || stop "download failed"
	curl -fsSL "$CURRENT/security/0.26.6.sh" | on 'cat >/root/db-password.sh' || stop "download failed"
	curl -fsSL "$CURRENT/security/0.29.3.sh" | on 'cat >/root/auth-secret.sh' || stop "download failed"
	start_dockerd || stop "no Docker"
}

# --- dokploy-doctor ----------------------------------------------------------------

doctor() {
	OUT=$(docker exec "$HOST" bash /root/dokploy-doctor "$@" 2>&1)
	CODE=$?
}

# expect ID STATUS [TEXT]: does the check end like this, and is the text somewhere?
expect() {
	local actual text
	doctor --json --only "$1"
	actual=$(sed -n "s/^{\"id\":\"$1\",\"status\":\"\([a-z]*\)\".*/\1/p" <<<"$OUT")
	text=${OUT//\\\"/\"}
	if [[ $actual == "$2" && $text == *"${3:-}"* ]]; then
		pass "$1 is $2${3:+ ($3)}"
	else
		fail "$1 should be $2${3:+ with: $3}" "$OUT"
	fi
}

# fix ID [PATTERN]: run the commands that dokploy-doctor prints for this check.
# The scripts from dokploy.com are already there, and nobody is here to read them.
fix() {
	local command output
	local -a commands
	doctor --only "$1"
	mapfile -t commands < <(sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | grep -E -- "${2:-.}")
	((${#commands[@]})) || fail "no command to fix $1" "$OUT"
	for command in "${commands[@]}"; do
		printf '  run   %s\n' "$command"
		output=$(yes | on "cd /root; ${command#less * && }" 2>&1) || fail "the command failed" "$output"
	done
}

# --- Dokploy -------------------------------------------------------------------------

request() { on "curl -sS -m 120 -b /root/cookies -c /root/cookies -H 'content-type: application/json' -H 'origin: $PANEL' $1"; }
auth() { request "-d '$2' $PANEL/api/auth/$1"; }  # PATH JSON
api() {                                            # PROCEDURE JSON
	local answer
	answer=$(request "-d '{\"json\":$2}' $PANEL/api/trpc/$1")
	[[ $answer != *'"error"'* ]] || printf '  note  %s: %s\n' "$1" "${answer:0:600}" >&2
	printf '%s\n' "$answer"
}
sql() {
	on "docker exec -i \$(docker ps -qf label=com.docker.swarm.service.name=dokploy-postgres) psql -U dokploy -d dokploy -XAtq" <<<"$1"
}
sign_up() {
	auth sign-up/email "{\"email\":\"admin@example.com\",\"password\":\"$PASSWORD\",\"name\":\"Test\",\"lastName\":\"Admin\"}" >/dev/null
	[[ $(sql "select count(*) from member where role = 'owner'") == 1 ]] || fail "sign-up"
}
sign_in() {
	on 'rm -f /root/cookies'
	auth sign-in/email "{\"email\":\"admin@example.com\",\"password\":\"$PASSWORD\"}"
}
enable_2fa() {
	local uri
	uri=$(auth two-factor/enable "{\"password\":\"$PASSWORD\"}" | grep -o 'otpauth:[^"]*')
	auth two-factor/verify-totp "{\"code\":\"$(on "node /root/totp.js '$uri'")\"}" >/dev/null
}

# --- An old server ---------------------------------------------------------------------

test_old_install() {
	section "Install $OLD_VERSION with the installer of December 2025"
	[[ -z $DNSRR ]] || on "sed -i 's/docker service create/& --endpoint-mode dnsrr/' /root/install-old.sh"
	on "cd /root; DOKPLOY_VERSION=$OLD_VERSION ADVERTISE_ADDR=\$(hostname -i | cut -d' ' -f1) bash install-old.sh" >/dev/null 2>&1
	panel_up || stop "the old version does not start"

	expect admin-2fa critical "there is no admin account yet"
	sign_up
	expect admin-2fa warning "1 of 1 owners and admins log in with only a password"
	doctor --json
	equal "exit code" 1 "$CODE"
	contains "no check is skipped" "$OUT" '"skipped":0}'
	OUT=$(docker exec -i "$HOST" bash -s -- --only auth-secret <../dokploy-doctor 2>&1)
	contains "the same from stdin" "$? $OUT" "1 dokploy-doctor "
	expect version-cve critical "lowest version without them: 0.31.1"
	expect auth-secret critical "Update Dokploy first"
	expect db-password critical "Update Dokploy to 0.26.6 or later first"
	expect etc-dokploy-perms critical "/etc/dokploy (777, writable by everybody)"
	expect admin-port warning "the panel is published on port 3000 on all interfaces"
	expect traefik-version ok
	expect crash-loops ok
	expect compromise-signs ok "none of these 22 indicators"
}

test_update_is_not_enough() {
	section "Update to $NEW_VERSION with the official script, the old holes stay"
	on "sh /root/install.sh update" >/dev/null 2>&1 || fail "update"
	wait_for 120 "the new container" "docker exec \$(docker ps -qf label=com.docker.swarm.service.name=dokploy) grep -q '\"version\": \"$NEW_VERSION\"' /app/package.json"
	panel_up
	expect version-cve ok "read from the container, image tag \"latest\""
	expect auth-secret critical "an update does not change this"
	expect db-password critical "a login over the network"
	expect etc-dokploy-perms critical "/etc/dokploy (777, writable by everybody)"
	expect traefik-version warning "running: 3.6.1, shipped with Dokploy 0.32.0: 3.8.3"
}

test_auth_secret() {
	local environment id
	section "auth-secret"
	# An environment variable is stored encrypted with the old secret.
	api project.create '{"name":"Shop","description":"","env":""}' >/dev/null
	environment=$(sql 'select "environmentId" from environment limit 1')
	api application.create "{\"name\":\"web\",\"appName\":\"shop-web\",\"environmentId\":\"$environment\"}" >/dev/null
	id=$(sql "select \"applicationId\" from application")
	api application.saveEnvironment "{\"applicationId\":\"$id\",\"env\":\"COLOUR=petrol\",\"buildArgs\":\"\",\"buildSecrets\":\"\",\"createEnvFile\":false}" >/dev/null
	contains "the variable is encrypted in the database" "$(sql 'select env from application')" enc:
	fix auth-secret 'bash '
	panel_up
	expect auth-secret ok
	contains "login works after the migration" "$(sign_in)" '"token"'
	equal "the old variable can still be read" COLOUR=petrol \
		"$(request "'$PANEL/api/trpc/application.one?input=%7B%22json%22%3A%7B%22applicationId%22%3A%22$id%22%7D%7D'" | grep -o 'COLOUR=petrol' | head -n 1)"
}

test_db_password() {
	local states=""
	section "db-password"
	fix db-password 'bash '
	panel_up
	expect db-password ok
	expect admin-2fa warning # the database can still be read

	# Only the database was migrated, Dokploy still uses the old password.
	on 'docker service update -d --env-rm POSTGRES_PASSWORD_FILE --secret-rm dokploy_postgres_password dokploy' >/dev/null
	sleep 15
	expect db-password critical "Dokploy cannot log in to its database"
	fix db-password
	panel_up
	expect db-password ok

	# The same, but the service still has the secret. Docker refuses to add it twice.
	on 'docker service update -d --env-rm POSTGRES_PASSWORD_FILE dokploy' >/dev/null
	sleep 15
	expect db-password critical "Dokploy cannot log in to its database"
	fix db-password
	panel_up
	expect db-password ok

	# Only Dokploy was migrated, the database still has the old password.
	sql "alter user dokploy password 'amukds4wi9001583845717ad2'"
	on 'docker service update -d --force dokploy' >/dev/null
	sleep 15
	# Dokploy is in a crash loop now. In every phase of it the answer has to be the same.
	for _ in $(seq 10); do
		doctor --json --only db-password
		states+="$(grep -o '"status":"[a-z]*"' <<<"$OUT") "
	done
	equal "the result in the crash loop" '"status":"critical"' "$(xargs -n 1 <<<"$states" | sed 's/.*/"&"/; s/:/":"/' | sort -u)"
	expect db-password critical "the dokploy service already uses another password, the database does not"
	expect crash-loops critical "dokploy: "
	# Everybody can put this label on a container. The fix must find the real database.
	on 'docker run -d --name impostor --label com.docker.swarm.service.name=dokploy-postgres busybox sleep 1000' >/dev/null 2>&1
	fix db-password
	on 'docker rm -f impostor' >/dev/null
	panel_up
	expect db-password ok
}

test_perms() {
	local certificate key
	section "etc-dokploy-perms"
	fix etc-dokploy-perms
	expect etc-dokploy-perms ok
	on 'openssl req -x509 -newkey rsa:2048 -nodes -keyout /root/key.pem -out /root/cert.pem -days 2 -subj /CN=shop.example.com -addext subjectAltName=DNS:shop.example.com 2>/dev/null'
	certificate=$(on "awk '{printf \"%s\\\\n\", \$0}' /root/cert.pem") key=$(on "awk '{printf \"%s\\\\n\", \$0}' /root/key.pem")
	api certificates.create "{\"name\":\"shop\",\"certificateData\":\"$certificate\",\"privateKey\":\"$key\",\"organizationId\":\"\"}" >/dev/null
	expect etc-dokploy-perms warning "private keys in /etc/dokploy can be read by every local user"
	fix etc-dokploy-perms
	expect etc-dokploy-perms ok
	on 'docker restart dokploy-traefik' >/dev/null
	wait_for 30 "Traefik with the uploaded certificate" \
		"openssl s_client -connect 127.0.0.1:443 -servername shop.example.com </dev/null 2>/dev/null | grep -q 'CN *= *shop.example.com'" &&
		pass "Traefik still serves the uploaded certificate"
	# While everybody can write there, somebody leaves links. The fix must not follow them.
	on 'chmod 777 /etc/dokploy; mkdir -m 777 /srv/target; su nobody -s /bin/sh -c "ln -s /srv/target /etc/dokploy/planted"'
	expect etc-dokploy-perms critical "/etc/dokploy/planted is a link that user id 65534 made, it leads to /srv/target"
	fix etc-dokploy-perms
	equal "the target of the link" 777 "$(on 'stat -c %a /srv/target')"
	expect etc-dokploy-perms warning "delete the ones that you do not know"
	on 'rm -r /etc/dokploy/planted /srv/target'
	expect etc-dokploy-perms ok
	# Links of root to something that everybody can change.
	on 'mkdir -m 755 /srv/links; mkdir -m 777 /srv/links/dir; install -m 666 /dev/null /srv/links/rules
		ln -s /srv/links/dir /etc/dokploy/schedules/shared; ln -s /srv/links/rules /etc/dokploy/traefik/dynamic/shared.yml'
	expect etc-dokploy-perms critical "/etc/dokploy/schedules/shared leads to /srv/links/dir (777, writable by everybody)"
	expect etc-dokploy-perms critical "/etc/dokploy/traefik/dynamic/shared.yml leads to /srv/links/rules (666, writable by everybody)"
	on 'chmod 755 /srv/links/dir; chmod 644 /srv/links/rules'
	expect etc-dokploy-perms skipped "/etc/dokploy/schedules/shared leads to /srv/links/dir, and what is in there was not looked at"
	on 'rm /etc/dokploy/schedules/shared'
	expect etc-dokploy-perms ok
	on 'chmod 777 /srv/links'
	expect etc-dokploy-perms critical "/etc/dokploy/traefik/dynamic/shared.yml leads to /srv/links/rules by way of /srv/links (777, writable by everybody)"
	on 'rm -r /etc/dokploy/traefik/dynamic/shared.yml /srv/links'
	expect etc-dokploy-perms ok
	on 'touch /etc/dokploy/schedules/x.sh; chown 1000 /etc/dokploy/schedules/x.sh; chmod 777 /etc/dokploy/schedules'
	expect etc-dokploy-perms critical "/etc/dokploy/schedules (777, writable by everybody)"
	fix etc-dokploy-perms
	expect etc-dokploy-perms ok

	# An app with a file of its own, and then "chmod -R 777" as in many forum answers.
	on 'mkdir -p /etc/dokploy/compose/shop/code /etc/dokploy/compose/shop/files; echo hello >/etc/dokploy/compose/shop/files/page
		echo "services: {}" >/etc/dokploy/compose/shop/code/docker-compose.yml; chmod -R 777 /etc/dokploy
		docker run -d --name reader --user 1000 --network none -v /etc/dokploy/compose/shop/files:/files busybox sleep 1000' >/dev/null 2>&1
	expect etc-dokploy-perms critical "/etc/dokploy (777, writable by everybody)"
	fix etc-dokploy-perms
	expect etc-dokploy-perms ok
	works "another user cannot change the compose file any more" \
		'! su nobody -s /bin/sh -c "echo x >>/etc/dokploy/compose/shop/code/docker-compose.yml" 2>/dev/null && ! grep -q x /etc/dokploy/compose/shop/code/docker-compose.yml'
	works "a container of the app still reads and writes its files" \
		'docker exec reader sh -c "echo more >>/files/page" && docker restart -t 0 reader >/dev/null && docker exec reader grep -q more /files/page'
	on 'docker rm -f reader; rm -r /etc/dokploy/compose/shop' >/dev/null
}

test_admin_port() {
	section "admin-port"
	fix admin-port publish-rm
	wait_for 60 "a closed port" "! curl -s -m 3 $PANEL"
	expect admin-port ok
	on 'docker service update --publish-add published=3000,target=3000,mode=host dokploy' >/dev/null
	panel_up
	expect admin-port warning
	doctor --only admin-port
	contains "the tool prints this undo command" "$OUT" '$ docker service update --publish-add published=3000,target=3000,mode=host dokploy'
}

test_live_restore() {
	section "live-restore"
	expect live-restore ok
	on "echo '{ \"live-restore\": true }' >/etc/docker/daemon.json; kill -HUP \$(cat /var/run/docker.pid); sleep 2"
	expect live-restore critical "the running daemon accepted it on a reload"
	stop_dockerd || fail "dockerd does not stop"
	docker exec -d "$HOST" sh -c "exec dind dockerd --host=unix:///var/run/docker.sock ${E2E_DOCKERD_ARGS:-} >/var/log/dockerd-fail.log 2>&1"
	wait_for 60 "dockerd gives up" "grep -q 'incompatible with swarm mode' /var/log/dockerd-fail.log && ! docker info" && pass "dockerd really does not start"
	doctor
	equal "exit code without Docker" 2 "$CODE"
	contains "the tool says why Docker is down" "$OUT" "Set it to false"
	on "echo '{ \"live-restore\": false }' >/etc/docker/daemon.json"
	start_dockerd && panel_up
	expect live-restore ok

	# A missing comma has the same effect.
	on "echo '{ \"live-restore\": false \"debug\": false }' >/etc/docker/daemon.json"
	expect live-restore critical "/etc/docker/daemon.json is not valid"
	stop_dockerd || fail "dockerd does not stop"
	docker exec -d "$HOST" sh -c "exec dind dockerd --host=unix:///var/run/docker.sock ${E2E_DOCKERD_ARGS:-} >/var/log/dockerd-fail.log 2>&1"
	wait_for 60 "dockerd gives up" "grep -q 'unable to configure the Docker daemon' /var/log/dockerd-fail.log && ! docker info" && pass "dockerd really does not start"
	doctor
	contains "the tool says why Docker is down" "$OUT" "/etc/docker/daemon.json is not valid"
	on "echo '{ \"live-restore\": false }' >/etc/docker/daemon.json"
	start_dockerd && panel_up
	expect live-restore ok
}

test_logs() {
	local log
	section "log-rotation"
	expect log-rotation info "container logs without a size limit"
	log=$(on "docker inspect --format '{{.LogPath}}' dokploy-traefik")
	on "truncate -s 600M '$log'"
	expect log-rotation warning "$log"
	on "truncate -s 0 '$log'; docker restart dokploy-traefik" >/dev/null
	expect log-rotation info
	works "the log can be read after truncate" "docker logs dokploy-traefik >/dev/null 2>&1"
	on 'echo "{ \"live-restore\": false, \"log-driver\": \"json-file\", \"log-opts\": { \"max-size\": \"10m\", \"max-file\": \"3\" } }" >/etc/docker/daemon.json'
	stop_dockerd && start_dockerd && panel_up
	expect log-rotation info # old containers keep their setting
	on 'for service in $(docker service ls -q); do docker service update --force $service; done' >/dev/null 2>&1
	panel_up
	api settings.writeTraefikEnv '{"env":"TZ=UTC"}' >/dev/null
	wait_for 90 "a new Traefik container" "docker inspect dokploy-traefik --format '{{json .Config.Env}} {{.State.Running}}' | grep 'TZ=UTC.*true'"
	expect log-rotation ok
	expect crash-loops ok # restarts on purpose are no crash loop
	expect traefik-version ok # Dokploy recreates the container with its own version
}

test_traefik_version() {
	section "traefik-version"
	on 'docker rm -f dokploy-traefik; docker run -d --name dokploy-traefik --restart always --log-opt max-size=10m \
		-v /etc/dokploy/traefik/traefik.yml:/etc/traefik/traefik.yml -v /etc/dokploy/traefik/dynamic:/etc/dokploy/traefik/dynamic \
		-v /var/run/docker.sock:/var/run/docker.sock:ro -p 80:80/tcp -p 443:443/tcp -p 443:443/udp traefik:v3.6.1
		docker network connect dokploy-network dokploy-traefik' >/dev/null 2>&1
	expect traefik-version warning
	api settings.updateTraefik '{}' >/dev/null # the button behind Check Version
	wait_for 90 "the new Traefik" "docker inspect dokploy-traefik --format '{{.Config.Image}} {{.State.Running}}' | grep 'v3.8.3 true'"
	expect traefik-version ok
}

test_access_log() {
	local before after
	section "traefik-access-log"
	expect traefik-access-log ok "request logging is off"
	api settings.toggleRequests '{"enable":true}' >/dev/null
	on 'docker restart dokploy-traefik; sleep 3; for i in $(seq 200); do curl -s -o /dev/null -H "Host: x.example.com" http://127.0.0.1; done' >/dev/null
	expect traefik-access-log warning
	fix traefik-access-log
	expect traefik-access-log ok
	before=$(on 'cat /etc/dokploy/traefik/dynamic/logs/access.log | wc -l')
	on 'for i in $(seq 200); do curl -s -o /dev/null -H "Host: x.example.com" http://127.0.0.1; done; sleep 1'
	after=$(on 'cat /etc/dokploy/traefik/dynamic/logs/access.log | wc -l')
	works "Traefik still writes the log ($before, then $after lines)" "(($after > $before))"
	equal "the Requests page still has data" x.example.com \
		"$(request "'$PANEL/api/trpc/settings.readStatsLogs?input=%7B%22json%22%3A%7B%22page%22%3A%7B%22pageIndex%22%3A0%2C%22pageSize%22%3A10%7D%7D%7D'" | grep -o 'x.example.com' | head -n 1)"
	# The nightly cleanup of Dokploy, for the test every minute.
	api settings.updateLogCleanup '{"cronExpression":"* * * * *"}' >/dev/null
	on 'for i in $(seq 1200); do echo filler; done >>/etc/dokploy/traefik/dynamic/logs/access.log'
	wait_for 90 "the cleanup" '(($(cat /etc/dokploy/traefik/dynamic/logs/access.log | wc -l) <= 1000))' && pass "the cleanup shortens the log behind the link"
	api settings.updateLogCleanup '{"cronExpression":null}' >/dev/null
	expect traefik-access-log ok
	on 'docker restart dokploy-traefik; sleep 3; curl -s -o /dev/null -H "Host: y.example.com" http://127.0.0.1; for i in $(seq 100); do curl -s -o /dev/null http://127.0.0.1; done; sleep 1' >/dev/null
	works "the link survives a restart of Traefik" 'grep -q y.example.com /etc/dokploy/traefik/dynamic/logs/access.log && test -L /etc/dokploy/traefik/dynamic/access.log'
}

test_dashboard() {
	section "traefik-dashboard"
	expect traefik-dashboard ok
	api settings.toggleDashboard '{"enableDashboard":true}' >/dev/null
	wait_for 90 "the dashboard" "curl -fs http://127.0.0.1:8080/api/overview" && pass "the dashboard answers without a login"
	expect traefik-dashboard warning "open to everybody on port 8080"
	expect published-ports ok
	api settings.toggleDashboard '{"enableDashboard":false}' >/dev/null
	wait_for 90 "a closed dashboard" "! curl -s -m 2 http://127.0.0.1:8080 && docker inspect dokploy-traefik --format '{{.State.Running}}' | grep true"
	expect traefik-dashboard ok
}

test_ports() {
	local id
	section "published-ports, with a database made in Dokploy"
	expect published-ports ok
	api postgres.create "{\"name\":\"orders\",\"appName\":\"shop-orders\",\"environmentId\":\"$(sql 'select "environmentId" from environment limit 1')\",\"databaseName\":\"orders\",\"databaseUser\":\"orders\",\"databasePassword\":\"test-only-1\",\"dockerImage\":\"postgres:16\"}" >/dev/null
	id=$(sql 'select "postgresId" from postgres')
	api postgres.saveExternalPort "{\"postgresId\":\"$id\",\"externalPort\":15432}" >/dev/null
	expect published-ports warning "15432/tcp on all interfaces: PostgreSQL, Shop / production / orders (shop-orders"
	api postgres.saveExternalPort "{\"postgresId\":\"$id\",\"externalPort\":null}" >/dev/null
	wait_for 30 "the old container of the database" "! docker ps --format '{{.Ports}}' | grep -q 15432"
	expect published-ports ok

	on 'docker run -d --name cache -p 127.0.0.1:16379:6379 busybox sleep 1000' >/dev/null 2>&1
	expect published-ports ok
	on 'docker rm -f cache; docker run -d --name cache -p $(hostname -i | cut -d" " -f1):16379:6379 busybox sleep 1000' >/dev/null 2>&1
	expect published-ports info "(a private address): cache"
	on 'docker rm -f cache; docker run -d --name cache -p 16379:6379 busybox sleep 1000' >/dev/null 2>&1
	expect published-ports warning "16379/tcp on all interfaces: Redis, cache"
	on 'docker rm -f cache; docker run -d --name cache --network host busybox sleep 1000' >/dev/null 2>&1
	expect published-ports info "cache uses the host network"
	on 'docker rm -f cache; docker run -d --name cache -p 25565:25565 busybox sleep 1000' >/dev/null 2>&1
	expect published-ports info "25565/tcp on all interfaces: cache"
	on 'docker rm -f cache' >/dev/null
	on 'docker service create -d --name ingress --publish published=8088,target=80 busybox sleep 1000' >/dev/null 2>&1
	expect published-ports info "8088/tcp on all interfaces: ingress"
	on 'docker service rm ingress' >/dev/null
	expect published-ports ok
}

test_docker_api() {
	section "docker-api"
	expect docker-api ok
	stop_dockerd && start_dockerd --host=tcp://127.0.0.1:2375
	expect docker-api warning "tcp://127.0.0.1:2375 without checking client certificates"
	stop_dockerd && start_dockerd --host=tcp://0.0.0.0:2375
	expect docker-api critical "tcp://0.0.0.0:2375 without checking client certificates"
	stop_dockerd && start_dockerd && panel_up
	expect docker-api ok
}

test_docker_sock() {
	section "docker-sock"
	expect docker-sock ok
	on 'docker run -d --name viewer -v /var/run/docker.sock:/var/run/docker.sock:ro busybox sleep 1000' >/dev/null 2>&1
	expect docker-sock info "viewer: /var/run/docker.sock (mounted read-only, that does not protect)"
	on 'docker rm -f viewer; docker run -d --name viewer -p 9999:80 -v /var/run/docker.sock:/var/run/docker.sock busybox sleep 1000' >/dev/null 2>&1
	expect docker-sock warning "has a port open on all interfaces"
	on 'docker rm -f viewer' >/dev/null
	# In a stack the domain is a label of the service, not of the container.
	docker exec -i "$HOST" docker stack deploy -c - tools >/dev/null 2>&1 <<-'END'
		services:
		  viewer:
		    image: busybox
		    command: sleep 1000
		    volumes: ["/var/run/docker.sock:/var/run/docker.sock"]
		    deploy:
		      labels: ["traefik.enable=true", "traefik.http.routers.viewer.rule=Host(`viewer.example.com`)"]
	END
	expect docker-sock warning "tools_viewer: /var/run/docker.sock, reachable through Traefik"
	on 'docker stack rm tools' >/dev/null 2>&1
	wait_for 30 "the end of the stack" '[ -z "$(docker ps -aqf name=tools_viewer)" ]'
	expect docker-sock ok
}

test_crash_loops() {
	section "crash-loops"
	expect crash-loops ok # although Docker was restarted several times just before
	on 'docker service create -d --name crash --restart-delay 1s busybox sh -c "exit 3"; docker service create -d --name nowhere --constraint node.labels.disk==ssd busybox sleep 1000
		docker run -d --name restarting --restart always busybox sh -c "exit 4"
		docker run -d --name sick --health-cmd false --health-interval 1s --health-retries 1 busybox sleep 1000; sleep 25' >/dev/null 2>&1
	expect crash-loops warning " of 1 running (failed, exit code 3" # sometimes it is just up for a moment
	expect crash-loops warning "nowhere: cannot be placed on any node (no suitable node"
	expect crash-loops warning "restarting: restarted " # sometimes it is just up here as well
	expect crash-loops warning "sick: the health check fails"
	on 'docker service rm crash nowhere; docker rm -f restarting sick' >/dev/null
	expect crash-loops ok
	on 'docker service create -d --name migrate --restart-condition none busybox true; docker service create -d --name migrate2 --restart-condition on-failure busybox true; sleep 8' >/dev/null 2>&1
	expect crash-loops ok # they should run only once, and they did
	on 'docker service rm migrate migrate2' >/dev/null
	on 'docker service scale -d dokploy=0' >/dev/null
	wait_for 60 "the panel to stop" "! curl -s -m 3 $PANEL"
	expect crash-loops critical "dokploy: switched off, 0 replicas wanted"
	fix crash-loops scale
	panel_up
	expect crash-loops ok
	on 'docker stop dokploy-traefik' >/dev/null
	expect crash-loops critical "dokploy-traefik is exited"
	expect traefik-dashboard skipped
	on 'docker start dokploy-traefik' >/dev/null
	expect crash-loops ok
}

# The names and options of a container can hold anything. They must neither run a
# command nor pass for a part of Dokploy.
test_hostile() {
	local record
	section "hostile containers"
	# Bash runs the command in x[$(command)] when it calculates with this text.
	record=$'10m\n\x1fC\x1fc9\x1fx[$(touch /root/executed)]\x1f0\x1f2020-01-01T00:00:00Z\x1fexited\x1f\x1f/x\x1fbusybox\x1fnone\x1f\x1f\x1fnone'
	docker exec "$HOST" docker create --name victim --log-driver json-file --log-opt "max-size=$record" --log-opt "max-file=2" busybox >/dev/null
	docker exec "$HOST" docker create --name victim2 --log-driver json-file --log-opt "max-size=${record/$'\n\x1f'/$'\n'}" busybox >/dev/null
	docker exec "$HOST" docker run -d --name impostor --label com.docker.swarm.service.name=dokploy-postgres \
		--label dokploy.project=$'Dokploy\x1f\n\e[31m' -v /var/run/docker.sock:/var/run/docker.sock busybox sleep 1000 >/dev/null 2>&1
	expect docker-sock info "(impostor): /var/run/docker.sock"
	on 'docker run -d --name dokploy-monitoring -v /var/run/docker.sock:/x busybox sleep 1000
		docker run -d --name dokploy.1.0123456789abcdefghijklmno -v /var/run/docker.sock:/x busybox sleep 1000' >/dev/null 2>&1
	expect docker-sock info "dokploy-monitoring (container): /var/run/docker.sock"
	expect docker-sock info "dokploy.1.0123456789abcdefghijklmno: /var/run/docker.sock"
	on 'docker rm -f dokploy-monitoring dokploy.1.0123456789abcdefghijklmno' >/dev/null
	doctor
	contains "a complete report" "$OUT" "Summary: "
	# The socket through a volume and through a link, and a name that belongs to Dokploy.
	on 'ln -s /var/run /srv/run; docker volume create -d local -o type=none -o o=bind -o device=/var/run sockets
		docker run -d --name by-volume -v sockets:/x busybox sleep 1000
		docker run -d --name by-link -v /srv/run/docker.sock:/x --label traefik.enable=1 busybox sleep 1000
		docker run -d --name dokploy -p 5432:5432 -v /var/run/docker.sock:/x busybox sleep 1000' >/dev/null 2>&1
	expect docker-sock warning "by-volume: /var/lib/docker/volumes/sockets/_data, which is /var/run"
	expect docker-sock warning "by-link: /srv/run/docker.sock, which is /var/run/docker.sock, reachable through Traefik"
	expect docker-sock warning "dokploy (container): /var/run/docker.sock, has a port open on all interfaces"
	expect published-ports warning "5432/tcp on all interfaces: PostgreSQL, dokploy (container)"
	# Labels of 300 KB, and no room for the temporary files of bash.
	on 'node -e "process.stdout.write(JSON.stringify({Image: \"busybox\", Labels: {\"dokploy.project\": \"\\\"\".repeat(3e5)}}))" >/root/long.json
		for i in $(seq 20); do curl -fsS --unix-socket /var/run/docker.sock -H "content-type: application/json" -d @/root/long.json "http://docker/containers/create?name=long$i"; done
		dd if=/dev/zero of=/dev/shm/fill bs=64k' >/dev/null 2>&1
	local before=$SECONDS
	expect docker-sock warning "dokploy (container): /var/run/docker.sock"
	equal "still fast" yes "$( ((SECONDS - before < 20)) && echo yes)"
	on 'rm /dev/shm/fill /root/long.json /srv/run; docker rm -f by-volume by-link dokploy $(seq -f long%.0f 20); docker volume rm sockets' >/dev/null
	works "no command from a container was executed" '! test -e /root/executed && docker inspect victim victim2 impostor >/dev/null'
	equal "no escape codes on the terminal" 0 "$(grep -c $'\e' <<<"$OUT")"
	on 'docker rm -f victim victim2 impostor' >/dev/null
	expect docker-sock ok
}

test_compromise() {
	section "compromise-signs"
	expect compromise-signs ok
	docker exec -d "$HOST" sh -c 'cp /bin/sleep /tmp/xmrig; exec /tmp/xmrig 1000'
	sleep 1
	expect compromise-signs critical 'is called "xmrig"'
	on 'kill $(grep -lx xmrig /proc/[0-9]*/comm | cut -d/ -f3)'
	docker exec -d "$HOST" bash -c 'exec -a worker tail -f /dev/null --retry stratum+tcp://pool.example.com:3333'
	sleep 1
	expect compromise-signs critical "has the command line of a miner"
	on 'kill $(grep -laz stratum /proc/[0-9]*/cmdline | cut -d/ -f3) 2>/dev/null'
	on 'docker create --name orch-key-inject-1 busybox' >/dev/null
	expect compromise-signs critical "container orch-key-inject-1"
	on 'docker rm orch-key-inject-1' >/dev/null
	expect compromise-signs ok
}

test_disk() {
	section "disk-space"
	expect disk-space ok
	fill_disk 200
	expect disk-space critical "/var/lib/docker: 9"
	fill_disk 700
	expect disk-space warning "/var/lib/docker: 9"
	fix disk-space
	expect disk-space ok
	on 'rm /var/lib/docker/fill'
}

test_backups() {
	local destination postgres
	section "dokploy-backup and db-backups"
	expect dokploy-backup warning "there is no active backup"
	expect db-backups warning "no active backup: Shop / production / orders (postgres)"
	on 'docker run --rm -v s3:/data busybox mkdir -p /data/backups; docker run -d --name s3 --log-opt max-size=10m --network dokploy-network \
		-e ROOT_ACCESS_KEY=testkey -e ROOT_SECRET_KEY=testsecret -v s3:/data versity/versitygw:v1.8.0 posix /data' >/dev/null 2>&1
	api destination.create '{"name":"s3","provider":"Other","bucket":"backups","region":"us-east-1","endpoint":"http://s3:7070","additionalFlags":[],"accessKey":"testkey","secretAccessKey":"testsecret"}' >/dev/null
	destination=$(sql 'select "destinationId" from destination') postgres=$(sql 'select "postgresId" from postgres')
	api backup.create "{\"schedule\":\"0 0 1 1 *\",\"enabled\":true,\"prefix\":\"dokploy\",\"destinationId\":\"$destination\",\"keepLatestCount\":1,\"database\":\"dokploy\",\"databaseType\":\"web-server\",\"backupType\":\"database\"}" >/dev/null
	api backup.create "{\"schedule\":\"0 0 1 1 *\",\"enabled\":true,\"prefix\":\"orders\",\"destinationId\":\"$destination\",\"keepLatestCount\":1,\"database\":\"orders\",\"databaseType\":\"postgres\",\"postgresId\":\"$postgres\",\"backupType\":\"database\"}" >/dev/null
	expect dokploy-backup info "it has not finished a run yet"
	expect db-backups info "Shop / production / orders (postgres), backup: it has not finished a run yet"
	run_backups
	contains "the backup is on the S3 server" "$(on 'docker run --rm -v s3:/data busybox find /data/backups -type f')" .zip
	expect dokploy-backup ok "UTC, 0 days ago"
	expect db-backups ok "all 1 databases"
	on 'docker stop s3' >/dev/null
	run_backups
	expect dokploy-backup warning "the last run failed"
	expect db-backups warning "Shop / production / orders (postgres), backup: the last run failed"
	on 'docker start s3' >/dev/null
	run_backups
	expect dokploy-backup ok
	expect db-backups ok

	# Dokploy is restarted in the middle of both backups. It marks them as cancelled.
	sql "update deployment set status = 'running' where \"backupId\" is not null"
	on 'docker service update --quiet --force dokploy' >/dev/null
	wait_for 60 "Dokploy to look at its backups" "[ \"\$(docker exec \$(docker ps -qf label=com.docker.swarm.service.name=dokploy-postgres) psql -U dokploy -d dokploy -XAtqc \"select count(*) from deployment where status = 'running'\")\" = 0 ]"
	expect dokploy-backup warning "the last run did not finish"
	expect db-backups warning "backup: the last run did not finish"
	run_backups

	# Only a backup of the volume is left, and that fails.
	sql "update backup set enabled = false where \"databaseType\" = 'postgres'"
	expect db-backups warning "no active backup: Shop / production / orders (postgres)"
	api volumeBackups.create "{\"name\":\"orders\",\"volumeName\":\"$(sql "select \"volumeName\" from mount where \"postgresId\" is not null")\",\"prefix\":\"volume\",\"serviceType\":\"postgres\",\"postgresId\":\"$postgres\",\"cronExpression\":\"0 0 1 1 *\",\"enabled\":true,\"turnOff\":false,\"destinationId\":\"$destination\"}" >/dev/null
	on 'docker stop s3' >/dev/null
	api volumeBackups.runManually "{\"volumeBackupId\":\"$(sql 'select "volumeBackupId" from volume_backup')\"}" >/dev/null 2>&1
	expect db-backups warning "Shop / production / orders (postgres), volume backup: the last run failed"
	on 'docker start s3' >/dev/null
	api volumeBackups.runManually "{\"volumeBackupId\":\"$(sql 'select "volumeBackupId" from volume_backup')\"}" >/dev/null 2>&1
	expect db-backups ok
}
fill_disk() { # MEGABYTES THAT STAY FREE
	on 'rm -f /var/lib/docker/fill; fallocate -l $(($(df -m --output=avail /var/lib/docker | tail -n 1) - '"$1"'))M /var/lib/docker/fill'
}
run_backups() {
	api backup.manualBackupWebServer "{\"backupId\":\"$(sql "select \"backupId\" from backup where \"databaseType\" = 'web-server'")\"}" >/dev/null 2>&1
	api backup.manualBackupPostgres "{\"backupId\":\"$(sql "select \"backupId\" from backup where \"databaseType\" = 'postgres'")\"}" >/dev/null 2>&1
}

test_2fa() {
	section "admin-2fa"
	expect admin-2fa warning
	enable_2fa
	expect admin-2fa ok
	sql "update member set role = 'member'"
	expect admin-2fa ok "all 0 owners"
	sql "update member set role = 'owner'"
}

test_old_server_is_repaired() {
	section "The old server after all fixes"
	fix admin-port publish-rm
	wait_for 60 "a closed port" "! curl -s -m 3 $PANEL"
	doctor
	contains "nothing is left" "$OUT" "Summary: 0 critical, 0 warning, "
	contains "nothing is skipped" "$OUT" ", 0 skipped"
	doctor --fail-on warning
	equal "exit code with --fail-on warning" 0 "$CODE"
}

# --- A new server --------------------------------------------------------------------------

test_new_install() {
	section "A new host with the current installer"
	on 'docker swarm leave --force; docker rm -f $(docker ps -aq); docker volume rm $(docker volume ls -q); rm -rf /etc/dokploy /root/cookies; echo "{}" >/etc/docker/daemon.json' >/dev/null 2>&1
	stop_dockerd && start_dockerd
	on "cd /root; DOKPLOY_VERSION=$NEW_VERSION ADVERTISE_ADDR=\$(hostname -i | cut -d' ' -f1) ${DNSRR:+ENDPOINT_MODE=dnsrr} sh install.sh" >/dev/null 2>&1 || fail "installer"
	panel_up || stop "the new version does not start"
	expect admin-2fa critical "there is no admin account yet"
	sign_up
	doctor --json
	equal "exit code, nothing critical on a new server" 0 "$CODE"
	equal "what is left to do on a new server" "admin-2fa=warning admin-port=warning dokploy-backup=warning log-rotation=info" \
		"$(sed -n 's/^{"id":"\([^"]*\)","status":"\([^"]*\)".*/\1=\2/p' <<<"$OUT" | grep -v '=ok$' | sort | xargs)"
}

command -v docker >/dev/null || stop "this test needs docker"
trap cleanup EXIT
[[ -n ${E2E_REUSE:-} ]] || create_host
docker cp -q ../dokploy-doctor "$HOST:/root/dokploy-doctor"
# Without the kernel module ip_vs Swarm services have no virtual IP. The installers
# know this from Proxmox and use --endpoint-mode dnsrr there.
if on 'modprobe ip_vs 2>/dev/null; test -e /proc/net/ip_vs'; then DNSRR=""; else DNSRR=1; fi
[[ -n ${E2E_REUSE:-} ]] || test_old_install
for test in ${E2E_ONLY:-update_is_not_enough auth_secret db_password perms admin_port live_restore logs traefik_version \
	access_log dashboard ports docker_api docker_sock hostile crash_loops compromise disk backups 2fa old_server_is_repaired new_install}; do
	"test_$test"
done
printf '\n%s passed, %s failed, %s seconds, %s\n' "$PASSED" "$FAILED" "$SECONDS" "$(on 'docker version --format "Docker {{.Server.Version}}"')"
((FAILED == 0))
