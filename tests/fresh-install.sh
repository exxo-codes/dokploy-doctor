#!/usr/bin/env bash
#
# Test on a machine where the official installer has just installed Dokploy.
# DESTRUCTIVE: it creates an admin account with a public password and then breaks
# the installation on purpose. Only for a throwaway machine such as a CI runner:
#
#   curl -sSL https://dokploy.com/install.sh | sudo sh
#   sudo tests/fresh-install.sh --destroy-this-server

set -u
[[ ${1:-} == --destroy-this-server ]] || {
	sed -n '3,9s/^# \{0,1\}//p' "$0"
	exit 2
}
DOCTOR=$(dirname "${BASH_SOURCE[0]}")/../dokploy-doctor
FAILED=0

expect() { # ID STATUS: look into the last JSON output
	local actual
	actual=$(sed -n "s/^{\"id\":\"$1\",\"status\":\"\([a-z]*\)\".*/\1/p" <<<"$OUT")
	if [[ $actual == "$2" ]]; then
		echo "pass  $1 is $2"
	else
		echo "FAIL  $1 is ${actual:-missing}, expected $2"
		FAILED=1
	fi
}
doctor() {
	OUT=$(bash "$DOCTOR" --json)
	CODE=$?
}
exit_code() {
	[[ $CODE == "$1" ]] && echo "pass  exit code $1" && return
	echo "FAIL  exit code $CODE, expected $1"
	FAILED=1
}

echo "== Fresh installation"
for ((i = 0; i < 90; i++)); do
	curl -fs -m 5 -o /dev/null http://127.0.0.1:3000/api/health && break
	sleep 2
done
curl -sS -m 60 -o /dev/null -H 'content-type: application/json' -H 'origin: http://127.0.0.1:3000' \
	-d '{"email":"admin@example.com","password":"Test-Passw0rd-1","name":"Test","lastName":"Admin"}' \
	http://127.0.0.1:3000/api/auth/sign-up/email
doctor
exit_code 0
for id in version-cve auth-secret db-password etc-dokploy-perms live-restore traefik-access-log docker-api \
	traefik-dashboard docker-sock crash-loops compromise-signs traefik-version db-backups; do
	expect "$id" ok
done
expect admin-port warning
expect admin-2fa warning
expect dokploy-backup warning
bash "$DOCTOR" --no-color

echo "== The same server after somebody made every known mistake"
database=$(docker ps -q -f label=com.docker.swarm.service.name=dokploy-postgres)
docker exec "$database" psql -q -U dokploy -d dokploy -c "alter user dokploy password 'amukds4wi9001583845717ad2'"
docker service update --quiet --env-rm BETTER_AUTH_SECRET_FILE --env-rm POSTGRES_PASSWORD_FILE dokploy
chmod 777 /etc/dokploy
mkdir -p /etc/docker && echo '{ "live-restore": true }' >/etc/docker/daemon.json
printf 'accessLog:\n  filePath: /etc/dokploy/traefik/dynamic/access.log\n' >>/etc/dokploy/traefik/traefik.yml
docker run -d --name viewer -v /var/run/docker.sock:/var/run/docker.sock:ro busybox sleep 1000
docker run -d --name database -p 5432:5432 busybox sleep 1000
docker service create --quiet -d --name web --publish 8088:80 busybox sleep 1000
docker service create --quiet -d --name crash --restart-delay 1s busybox false
sleep 30
doctor
exit_code 1
for id in auth-secret db-password etc-dokploy-perms live-restore; do expect "$id" critical; done
for id in traefik-access-log published-ports crash-loops; do expect "$id" warning; done
expect docker-sock info
grep -o '8088/tcp on all interfaces: web' <<<"$OUT" || {
	echo "FAIL  the port of the Swarm service web is missing"
	FAILED=1
}
bash "$DOCTOR" --no-color
exit "$FAILED"
