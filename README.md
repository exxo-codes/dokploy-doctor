<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.svg"><img src="docs/hero-light.svg" alt="dokploy-doctor. Checks the server that runs Dokploy. Finds holes an update leaves open. Tells you the command that fixes it. Changes nothing." width="828"></picture></p>

<p align="center">
<a href="../../actions/workflows/ci.yml"><img src="../../actions/workflows/ci.yml/badge.svg" alt="CI"></a>
<a href="../../actions/workflows/e2e.yml"><img src="../../actions/workflows/e2e.yml/badge.svg" alt="Real installation"></a><br>
<a href="#run-it">Run it</a> · <a href="#checks">Checks</a> · <a href="#what-it-does-not-do">What it does not do</a> · <a href="#json-and-cron">JSON and cron</a>
</p>

A read-only health and security check for the server that runs [Dokploy](https://dokploy.com).

It is one Bash file. You run it as root on the server where the Dokploy panel runs. It reads the Docker state, a few files and a few rows of the Dokploy database, compares them with known problems, and prints what it found, why it matters and the exact fix. It changes nothing.

<p align="center">
<picture><source media="(prefers-color-scheme: dark)" srcset="docs/update-dark.svg"><img src="docs/update-light.svg" alt="The official update from 0.26.5 to 0.32.0: the panel starts and shows no warning, no CVE is known for this version. It looks done." width="412"></picture>
<picture><source media="(prefers-color-scheme: dark)" srcset="docs/doctor-dark.svg"><img src="docs/doctor-light.svg" alt="dokploy-doctor on the same server: the login secret is public, the database password is public, every local user can write to /etc/dokploy. 3 critical findings, each with its fix." width="412"></picture>
</p>

## Why

**Some holes stay open after an update.** Dokploy fixed these problems for new installations. An older server keeps them, no matter which Dokploy version runs on it, until somebody repairs it by hand:

| Problem | Servers installed before | What an update does |
| --- | --- | --- |
| Logins are signed with a secret from the public source code (CVE-2026-45631) | 12 May 2026 | Nothing. Dokploy v0.32.0 still falls back to that secret and writes a warning to its log. |
| The Dokploy database has a password from the public source code (CVE-2026-24840) | 27 January 2026 | Nothing. |
| `/etc/dokploy` is writable by every user (CVE-2026-129315) | 12 November 2026 | Nothing. |

This was checked in a test: v0.26.5 with the installer of December 2025, then `install.sh update` to v0.32.0. All three problems were still there.

**The panel does not check its own server.** Dokploy has a Security tab for remote servers. For the main server the tab is hidden ([sections.ts](https://github.com/Dokploy/dokploy/blob/v0.32.0/apps/dokploy/src/components/dashboard/infrastructure/sections.ts), `security: !isLocal`).

**Some settings only hurt later.** One example is `"live-restore": true`, which the Dokploy hardening guide recommends. On a Swarm node Docker accepts it on a reload, and then refuses to start after the next reboot.

## Run it

Download one file at a tagged version, read it, run it:

```sh
curl -fsSLO https://raw.githubusercontent.com/exxo-codes/dokploy-doctor/v0.1.0/dokploy-doctor
less dokploy-doctor
sudo bash dokploy-doctor
```

It needs Bash 4.2 or later, the `docker` command, and the usual GNU tools (coreutils, findutils, grep, sed, awk). There is nothing to build and nothing else to install.

## What you get

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/report-dark.svg"><img src="docs/report-light.svg" alt="Output of dokploy-doctor. Critical, auth-secret: the login secret is public, anybody can become admin, with the command for the official migration. Critical, etc-dokploy-perms: /etc/dokploy can be changed by users other than root, with the chown and chmod command. Warning, traefik-version: Traefik 3.6.1 is older than the version for Dokploy 0.32.0. Summary: 3 critical, 4 warning, 1 info, 11 ok, 0 skipped." width="828"></picture></p>

This is shortened from a real run on the test server described above, after the update to v0.32.0. In the terminal, every finding also says why it matters and where the claim comes from.

<details>
<summary>The same run as text, the parts marked with <code>[...]</code> are cut</summary>

```text
dokploy-doctor 0.1.0, Dokploy 0.32.0

CRITICAL auth-secret
  the login secret is public, anybody can become admin
    - the dokploy service has neither BETTER_AUTH_SECRET nor BETTER_AUTH_SECRET_FILE
    - an update does not change this: Dokploy still falls back to the default and only logs a
      warning
  Why     Whoever knows this value can forge a login: the CVE describes how a stranger becomes
          admin without a password and runs commands on this server. Servers installed before 12
          May 2026 have this problem until the secret is migrated.
  Fix     Run the official migration. Everybody has to log in again once.
            $ curl -fsSL https://dokploy.com/security/0.29.3.sh -o auth-secret.sh
            $ less auth-secret.sh && bash auth-secret.sh
          If the panel was reachable from the internet, also look for users, API keys and SSH
          keys that you do not know.
  Source  CVE-2026-45631
          Dokploy source: packages/server/src/lib/auth-secret.ts
          https://docs.dokploy.com/docs/core/troubleshooting/instance#rotate-the-auth-secret

[...]

CRITICAL etc-dokploy-perms
  /etc/dokploy can be changed by users other than root
    - /etc/dokploy (777, writable by everybody)
  Why     Dokploy and Traefik read these files as root, and Dokploy runs the schedule scripts
          and compose files in them. Whoever can write here, for example a hacked service with
          its own user account, becomes root. The installer set 0777 until 12 November 2026.
          Neither the update script nor Dokploy repairs an old server.
  Fix       $ chown root:root /etc/dokploy && chmod 755 /etc/dokploy
          Then look at schedules, traefik and compose in /etc/dokploy for files that you do not
          know.
  Source  CVE-2026-129315
          https://github.com/Dokploy/website/commits/main/apps/website/public/install.sh

[...]

WARNING  traefik-version
  Traefik 3.6.1 is older than the version for Dokploy 0.32.0 (3.8.3)
    - running: 3.6.1, shipped with Dokploy 0.32.0: 3.8.3
  Why     Updating Dokploy does not update Traefik, that is a separate step. Traefik is the part
          that faces the internet.
  Fix     Infrastructure > Dokploy Server > Traefik > Check Version. Apps are unreachable for a
          few seconds, ports and environment are kept.
          Without the panel:
          https://docs.dokploy.com/docs/core/troubleshooting/instance#recreate-traefik-service
  Source  Dokploy source: packages/server/src/setup/traefik-setup.ts, install.sh (update)
          https://docs.dokploy.com/docs/core/web-server#updating-traefik

[...]

OK
  version-cve, live-restore, traefik-access-log, published-ports, docker-api, traefik-dashboard,
  docker-sock, crash-loops, compromise-signs, disk-space, db-backups
    - version-cve: no CVE known for Dokploy 0.32.0 as of 2026-12-27
    - compromise-signs: none of these 22 indicators found, which does not prove that the server
      is clean

Summary: 3 critical, 4 warning, 1 info, 11 ok, 0 skipped
```

</details>

## Checks

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/checks-dark.svg"><img src="docs/checks-light.svg" alt="What it looks at on the server that runs Dokploy. Dokploy: version, login secret, database password, file rights, 2FA. Traefik: version, dashboard, access log. Docker: open ports, API, socket, crashing services, logs. Data: backups that really ran, free disk space. Break-ins: traces of known attacks and crypto miners. It reads only." width="828"></picture></p>

Each check has a fixed id and ends with one status: `ok`, `info`, `warning`, `critical` or `skipped`. A check that could not run is `skipped` and says why. It is never reported as `ok`.

- **critical**: somebody without admin rights can take over the server with publicly known steps, there are signs that it already happened, or Dokploy is down or about to go down.
- **warning**: weakens the server, or needs a second problem to do harm.
- **info**: good to know.

| Id | What it looks at | Can be |
| --- | --- | --- |
| `version-cve` | The running Dokploy version against a table made from the official CVE records. The table is part of the file and has a date. After 60 days the check says that the table is old. | critical |
| `auth-secret` | Whether logins are signed with a secret from the public source code (CVE-2026-45631) | critical |
| `db-password` | Whether the Dokploy database accepts the password from the public source code (CVE-2026-24840), also when only one of the two services was migrated | critical |
| `etc-dokploy-perms` | Files in `/etc/dokploy` that others can change (CVE-2026-129315), and private keys that others can read. It looks at everything in `traefik`, `schedules`, `ssh` and `volume-backups`, and for each app at its directories and compose file. Links that another user left there are a warning. A link of root counts as what it leads to, together with every directory on the way there. If somebody would have to look into a directory there, the check does not do that and is `skipped`. The printed commands never follow a link. The other code and the data of apps are not looked at. | critical |
| `admin-port` | The panel published on port 3000 without TLS | warning |
| `live-restore` | The `live-restore` setting, and errors in `daemon.json`. With either of them Docker does not start again on a Swarm node. | critical |
| `traefik-access-log` | An access log in the directory that Traefik watches, so that Traefik reads its configuration again on every request | warning |
| `log-rotation` | Container logs without a size limit, warning from 500 MB for one log or 2 GB for all | warning |
| `published-ports` | Ports that Docker opens on all interfaces, warning for databases and similar services. Ports on a private address are listed as info. | warning |
| `docker-api` | The Docker API on TCP without client certificates | critical |
| `traefik-dashboard` | The Traefik dashboard published on port 8080 without a login | warning |
| `docker-sock` | Other services and containers that have the Docker socket, also through a volume or a link. Warning if they are reachable from outside. Other ways to control the server, such as `privileged`, are not looked at. | warning |
| `crash-loops` | Services that keep crashing, cannot be placed on a node or fail their health check. Critical if it is a part of Dokploy itself, also when the panel or its database is switched off. Info if it is over. | critical |
| `compromise-signs` | Traces of the attack in [issue #5156](https://github.com/Dokploy/dokploy/issues/5156) and of well-known crypto miners | critical |
| `traefik-version` | A Traefik that is older than the one this Dokploy version ships, because updating Dokploy does not update Traefik | warning |
| `disk-space` | `/` and the Docker data directory, warning above 90 percent, critical from 97 percent | critical |
| `dokploy-backup` | Whether Dokploy itself has an active backup and whether the last run worked. A run that failed, was cancelled or never ended is a warning. So is a last good run more than 35 days ago, from 9 days on it is info. | warning |
| `db-backups` | Databases in Dokploy without an active backup, and the same look at the last run of each backup and volume backup of a database. Databases inside Compose are only seen if they have a backup. | warning |
| `admin-2fa` | Owners and admins who log in with only a password. Critical if there is no admin account yet, because the first visitor becomes the owner. | critical |

`dokploy-doctor --list` prints the same list.

## What it does not do

- It changes nothing and writes nothing to disk. There is no `--fix` option on purpose: you read the fix and run it yourself.
- It connects to no other machine. All data stays on the server.
- It never prints a password, secret, token or e-mail address. Names of projects, services and containers are in the output.
- It makes at most one login attempt on the Dokploy database, with the password that Dokploy itself published, and only if the configuration or a Dokploy that is not healthy gives a reason. The database is read in read-only transactions.
- It looks at the server it runs on. In a cluster it also sees the services and their ports, but not the files, disks and single containers of the other nodes. The output then says how many nodes were left out.
- It does not look at remote servers that you added in Dokploy, at the operating system (updates, SSH, firewall rules), or inside your apps and their images.
- It cannot see a cloud firewall in front of the server, and it cannot prove that a server was not attacked.

It has to run as root, because access to the Docker socket is root access anyway. That is a good reason to read the file first.

## Options

```text
Usage: dokploy-doctor [options]

Read-only health and security check for the server that runs Dokploy itself.
Run it as root on that server. It changes nothing.

  --json              machine-readable output
  --fail-on LEVEL     exit with 1 from this level on: critical (default), warning, never
  --only ID[,ID...]   run only these checks
  --skip ID[,ID...]   leave these checks out
  --list              list all checks and exit
  --no-color          no colours (also with NO_COLOR=1 or without a terminal)
  --version           print the version and exit
  --help              print this help and exit

Exit codes: 0 nothing at or above the --fail-on level, 1 findings, 2 the tool
could not run (no root, no Docker, not a Dokploy server, wrong option).
```

The script also works from a pipe. This checks a server without leaving a file on it:

```sh
ssh root@server.example.com bash -s -- --json < dokploy-doctor
```

## JSON and cron

`--json` prints one object. Every result has the fields `id`, `status`, `title`, `evidence`, `why`, `fix` and `source`.

```sh
sudo bash dokploy-doctor --json | jq -r '.results[] | select(.status == "critical") | .title'
```

`nodes_not_checked` is the number of other nodes in the Swarm, normally 0.

If the tool cannot run, the exit code is 2 and the object has an `error` field instead of `results`.

A daily cron job in `/etc/cron.d/dokploy-doctor` that only sends mail if there is something to do, provided that the server can send mail:

```text
MAILTO=root
15 6 * * * root out=$(bash /root/dokploy-doctor --fail-on warning --skip admin-port 2>&1) || echo "$out"
```

Use `--skip` for findings that you know and accept. The skipped checks are counted in the summary, so nobody takes them for `ok`.

## How it was tested

- The unit tests (`tests/run.sh`) answer for Docker with prepared files. They cover version ranges, ports, JSON, options and every reason to skip a check. They ran with Bash 4.2, 4.4 and 5.2.
- The end-to-end test (`tests/e2e.sh`) installs a real old Dokploy in a throwaway host, brings it into the bad state of each check, applies the fix and looks if the check turns `ok`. It uses the printed command where there is one, otherwise the API call behind the button in the panel or the change that the text describes. After that it installs the current version on an empty host and looks for false alarms. It ran with Docker 28.5.0 and 29.10.2 and with Dokploy v0.26.5 and v0.32.0.
- Both tests also try containers whose labels, log options and names contain shell commands, line breaks, very long texts or the name of another service, links in `/etc/dokploy` that lead to other files of the system, and a server without room for temporary files. The tool runs as root, so none of that may run a command, change a result or stop the report.
- By hand, not in a test script: a Swarm with a second node, and a Docker API with TLS.

Not tested, only read in the source code or the documentation: UFW and the ufw-docker rules, an external database, Dokploy versions between v0.26.5 and v0.32.0, and rootless Docker.

## Development

```sh
tests/run.sh                                                      # needs python3
shellcheck -x dokploy-doctor tests/*.sh tests/stub/*
tests/e2e.sh                                                      # needs Docker, 12 GB of disk and about 12 minutes
GITHUB_TOKEN=... python3 scripts/update-cves.py --discover        # new CVE records, new table
```

`dokploy-doctor` has one function per check. To add a check, add a line to `CHECKS`, write `check_<id>`, end every path with one result, and add a case to both tests. Please add the source of every claim: a CVE id, a Dokploy issue, or a path in the source code.

The table of CVEs comes from [CVEProject/cvelistV5](https://github.com/CVEProject/cvelistV5). The ids are in `scripts/cve-ids.txt`. A monthly workflow fails when the table is out of date.

If a check is wrong on your server, please open an issue with its part of the output. Look through the output first and remove names that you do not want to publish.

## Licence

[MIT](LICENSE). This is a community project. It is not affiliated with or endorsed by Dokploy.
