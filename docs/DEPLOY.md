# Deploying and running andriguez.dev

How the production server is set up, how changes reach it, and how backups work. The server runs Ubuntu on a Hetzner VPS; the repository lives at `/srv/portfolio`.

## Ground rules

- **Changes go one way: PC → GitHub → server.** Never edit files on the server by hand. Code reaches the server through CI and the deploy timer; server configuration goes through the Ansible playbook in `ansible/`.
- **Secrets never go in the repo.** They live in the Ansible vault (`ansible/group_vars/all/vault.yml`, encrypted, not committed). Ansible writes them to the server.

| What | Where |
| --- | --- |
| Repository | `/srv/portfolio` (owned by `deploy`) |
| Compose files and scripts | `/srv/portfolio/deploy/` |
| Secrets on the server | `/srv/portfolio/deploy/.env` (mode `600`, written by Ansible) |
| Deployed version | `/srv/portfolio/deploy/.deployed` |
| Local backups and the backup log | `/srv/backups/` |
| Off-site backups | Cloudflare R2, through the `r2crypt:` rclone remote |

---

## 1. Server setup (Ansible)

The server is described in `ansible/`:

| Role | What it sets up |
| --- | --- |
| `base` | Base packages, timezone, automatic security updates with a reboot at 04:30 when needed, 2 GB swap (`vm.swappiness=10`) |
| `ssh` | Keys only, no root login, no X11 forwarding, `MaxAuthTries 4` |
| `firewall` | ufw: SSH only on `wg0`; 80, 443 and WireGuard (51820/udp) open; everything else denied |
| `docker` | Docker Engine and the compose plugin from Docker's apt repository (pinned signing key) |
| `wireguard` | `wg0` with the server key from the vault and the peers from `group_vars/all/vars.yml` |
| `app` | The `deploy` service account, the repo, `.env`, GitHub tokens, rclone (pinned release) and its config, the backup cron, the deploy service and timer |

### 1.1 Prerequisites (once, by hand)

- **Server:** Ubuntu on Hetzner, with an admin user that has an SSH key and sudo.
- **Hetzner Cloud firewall:** inbound TCP 80, TCP+UDP 443 and UDP 51820. No TCP 22 once WireGuard is up.
- **DNS (Cloudflare):** `A` records for `andriguez.dev` and `www` pointing to the server's public IP; an `A` record for `admin` pointing to `10.8.0.1` with the proxy **off** (grey cloud).
- **Cloudflare API token** that can only edit DNS for `andriguez.dev` (for the admin site's certificate).
- **Cloudflare R2:** a bucket for backups, an R2 token limited to that bucket, and a lifecycle rule that deletes objects after 14 days.
- **GitHub tokens:** see [section 6](#6-github-tokens).
- **Admin machine:** WSL (or Linux) with Ansible installed through pipx, the SSH key loaded in an agent, and the WireGuard client configured (see [section 2.3](#23-wireguard-devices)).

```bash
sudo apt install -y pipx && pipx ensurepath
pipx install --include-deps ansible
pipx inject --include-apps ansible ansible-lint
```

### 1.2 Secrets (the vault)

The vault holds every secret the server needs. Edit it with `ansible-vault edit ansible/group_vars/all/vault.yml`.

| Key | Content |
| --- | --- |
| `vault_wg_private_key` | The server's WireGuard private key |
| `vault_app_env` | The full contents of `deploy/.env` (see below), as a `!unsafe \|` block |
| `vault_rclone_conf_b64` | `rclone.conf` encoded with `base64 -w0` (the `re-cloudflare` S3 remote and the `r2crypt` crypt remote) |
| `vault_deploy_github_token` | Deploy token (section 6) |
| `vault_deploy_ghcr_token` | Registry token (section 6) |

`deploy/.env` contains:

| Setting | What it's for |
| --- | --- |
| `MYSQL_ROOT_PASSWORD`, `MYSQL_PASSWORD` | Database passwords; the MySQL container creates its users from these on first start. |
| `JWT_SECRET` | Signs the login tokens. Changing it logs everyone out. |
| `TOTP_ENC_KEY` | Encrypts the stored 2FA secret. **Changing it means enrolling 2FA again.** |
| `ADMIN_PASSWORD_HASH` | bcrypt hash of the admin password. |
| `COOKIE_SECURE` | `true`: login cookies are only sent over HTTPS. |
| `GITHUB_REPO`, `GITHUB_TOKEN` | Read by the backend for the changelog and trash (changelog token, section 6). |
| `BACKUP_HEARTBEAT_URL` | Pinged by `backup.sh` after a successful backup. |
| `CLOUDFLARE_API_TOKEN` | Lets Caddy get the admin site's certificate through a DNS challenge. |

Generating new values:

```bash
python3 -c 'import secrets; print(secrets.token_urlsafe(24))'                          # database passwords
python3 -c 'import secrets; print(secrets.token_urlsafe(48))'                          # JWT_SECRET
python3 -c 'import base64,os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())' # TOTP_ENC_KEY
docker run --rm -it caddy:2 caddy hash-password                                       # ADMIN_PASSWORD_HASH
```

In `.env`, put the admin hash in single quotes (`ADMIN_PASSWORD_HASH='$2a$14$...'`), because it contains `$` signs.

### 1.3 Running the playbook

From `ansible/`, over WireGuard:

```bash
ansible-lint site.yml
ansible-playbook -i inventory.ini site.yml --check --diff -K -J   # preview, changes nothing
ansible-playbook -i inventory.ini site.yml --diff -K -J           # apply
```

`-K` asks for the sudo password, `-J` for the vault password. A second run should report `changed=0`.

Tasks that write secrets use `diff: false`, so their content never appears in the output: `ok` means the server already matches, `changed` means the content or permissions differ.

### 1.4 New server

1. Create the server and complete the prerequisites (1.1).
2. Run the playbook against the public IP for the first time:
   ```bash
   ansible-playbook -i '<public IP>,' site.yml --diff -K -J -u andi
   ```
   The `wireguard` role brings up the tunnel before the `firewall` role closes public SSH; the open session survives the firewall change.
3. Point the `Endpoint` of each WireGuard client to the new IP, connect, and from then on use `inventory.ini` (`vps-wg`, `10.8.0.1`).
4. Remove TCP 22 from the Hetzner Cloud firewall.
5. The deploy timer deploys the newest green commit within 5 minutes. Check with `sudo journalctl -fu portfolio-deploy`.
6. Restore the latest backup (section 5.4), or for an empty site: open `https://admin.andriguez.dev` through the tunnel, log in, and **enroll 2FA right away**. Store the recovery codes in the password manager, not on your phone.

---

## 2. Accounts and access

### 2.1 Accounts

- **`admin`:** SSH key over WireGuard only, sudo with password. Not in the `docker` group and holds no GitHub credentials, so Docker and the logs need sudo.
- **`deploy`:** service account. No password, no login shell, no sudo. Owns `/srv/portfolio` and `/srv/backups`, runs the deploy timer and the backup cron. Member of `docker` (root-equivalent: accepted, see section 9).

Compose commands run as `deploy`, because only `deploy` can read `.env`. Add to `admin`'s `~/.bashrc`:

```bash
alias dcp='sudo -u deploy docker compose --env-file /srv/portfolio/deploy/.env --env-file /srv/portfolio/deploy/.deployed -f /srv/portfolio/deploy/docker-compose.prod.yml'
```

Then `dcp ps`, `dcp logs --tail=50 backend`, and so on.

### 2.2 SSH

SSH is only reachable through WireGuard. On the admin machine, in `~/.ssh/config`:

```
Host vps-wg
    HostName 10.8.0.1
    User admin
    IdentityFile ~/.ssh/<key file>
```

### 2.3 WireGuard devices

| Device | Tunnel address |
| --- | --- |
| Server | `10.8.0.1` |
| PC | `10.8.0.2` |
| Phone | `10.8.0.3` |

**Adding a device:**

1. In the WireGuard app: **Add empty tunnel** (PC) or **Create from scratch** (phone). The app generates the device's private key. Never copy a config from one device to another.
2. Fill in the config, with the server's public key (`sudo wg show wg0 public-key`):
   ```ini
   [Interface]
   PrivateKey = (generated by the app)
   Address = 10.8.0.4/32

   [Peer]
   PublicKey = <server public key>
   Endpoint = <server public IP>:51820
   AllowedIPs = 10.8.0.1/32
   PersistentKeepalive = 25
   ```
   `AllowedIPs = 10.8.0.1/32` sends only traffic for the server through the tunnel.
3. Add the device's public key to `wg_peers` in `ansible/group_vars/all/vars.yml`, commit, and run the playbook. Peers are applied with a reload, so existing tunnels stay up.
4. Activate the tunnel and check: `ping 10.8.0.1` from the device, and a recent `latest handshake` in `sudo wg show`.

**Removing a device** (for example a lost phone): remove its entry from `wg_peers` and run the playbook.

Changing the server's `Address` or `ListenPort` needs a restart (`sudo systemctl restart wg-quick@wg0`), which drops the tunnel.

### 2.4 The admin site

The CMS is at `https://admin.andriguez.dev`:

- The `admin` DNS record points to `10.8.0.1`, an address that only exists inside the tunnel.
- Let's Encrypt can't reach a private address, so Caddy proves ownership through a DNS record instead (Caddy is built with the Cloudflare DNS plugin; it uses `CLOUDFLARE_API_TOKEN`).
- The admin site block only answers requests from `10.8.0.0/24`; anything else gets a 404. On the public site, the admin, login and 2FA routes and every write to the API return 404.

---

## 3. Continuous deployment

### 3.1 How it works

1. CI (on `main`, after all checks pass) pushes `ghcr.io/andriguez/portfolio-backend:<sha>` and `ghcr.io/andriguez/portfolio-caddy:<sha>`. The Caddy image contains the built frontend and the Caddyfile.
2. `portfolio-deploy.timer` runs `deploy/deploy.sh` as `deploy` every 5 minutes.
3. The script asks the GitHub API (with the deploy token) for the newest successful CI run on `main`. If that commit is already deployed, it exits.
4. Otherwise it checks out that commit (so the compose file matches the images), pulls the images, runs `backup.sh`, writes the SHA to `deploy/.deployed`, and runs `docker compose up -d --wait`.
5. If the backend healthcheck does not pass, the unit fails. The failed commit is not retried: fix forward with a new push, or roll back.

The packages on ghcr.io are public; the registry token is configured for when they become private (section 6).

### 3.2 Day to day

| Task | Command |
| --- | --- |
| See the deploy log | `sudo journalctl -u portfolio-deploy -n 50` |
| Follow a deploy live | `sudo journalctl -fu portfolio-deploy` |
| Next timer run | `systemctl list-timers portfolio-deploy.timer` |
| Deploy now | `sudo systemctl start portfolio-deploy` |
| Pause deploys | `sudo systemctl stop portfolio-deploy.timer` |
| Roll back | see 3.3 |
| Container status and logs | `dcp ps`, `dcp logs --tail=100 backend` |

### 3.3 Rolling back

The timer always moves to the newest green commit, so stop it first or it undoes the rollback within 5 minutes:

```bash
sudo systemctl stop portfolio-deploy.timer
sudo -u deploy -H bash /srv/portfolio/deploy/deploy.sh <old-sha>
```

Push the fix, wait for green CI, then resume:

```bash
sudo systemctl start portfolio-deploy.timer
```

- A rollback restores the code, **not the database**. If a migration ran, restore the backup taken right before the deploy (section 5.4).
- Images older than 7 days are pruned from the server; older SHAs are pulled again from ghcr.io.

---

## 4. Caddy (web server and TLS)

The Caddyfile (`deploy/caddy/Caddyfile`) is baked into the Caddy image, and Caddy's admin API is off. Changes go through the repository and CI like any other change; there is no reload on the server.

To check a change before pushing, build the image locally and validate it:

```bash
docker build -f deploy/caddy/Dockerfile -t caddy-test .
docker run --rm -e CLOUDFLARE_API_TOKEN=dummy caddy-test caddy validate --config /etc/caddy/Caddyfile
```

To tidy the formatting, run `caddy fmt` on the PC and commit the result.

Check the headers from outside after a deploy:

```bash
curl -sI https://andriguez.dev/ | grep -iE 'strict-transport|content-security|x-frame|permissions-policy'
curl -sI https://andriguez.dev/.env | head -1      # should be 404
```

---

## 5. Backups

### 5.1 What happens

Every night at 03:15, and before every deploy, `deploy/backup.sh` (as `deploy`):

1. dumps the database (`mysqldump`) and archives the uploads and CV files into `/srv/backups` (files readable only by `deploy`);
2. checks the archives;
3. deletes local copies older than 14 days;
4. copies new files to Cloudflare R2 through the **`r2crypt:`** remote, which encrypts file contents and names before upload;
5. pings `BACKUP_HEARTBEAT_URL`.

R2 keeps copies for 14 days (bucket lifecycle rule).

The rclone config and the cron entry are managed by Ansible.

### 5.2 Checking that backups run

```bash
tail -n 20 /srv/backups/backup.log                                  # last run ends with "done"
sudo -u deploy -H rclone lsf r2crypt: | grep '^db-' | tail -n 3     # newest dumps in R2
```

To run a backup by hand, the way cron does:

```bash
sudo -u deploy -H bash /srv/portfolio/deploy/backup.sh
```

### 5.3 Verifying a backup

Without touching the live database, as `deploy` (the data never leaves the server):

```bash
sudo -u deploy -H rclone copy r2crypt:db-YYYY-MM-DD-HHMM.sql.gz /tmp/restorecheck/
sudo gzip -t /tmp/restorecheck/db-*.sql.gz && echo "archive OK"
sudo zcat /tmp/restorecheck/db-*.sql.gz | grep -c 'CREATE TABLE'     # number of tables
sudo zcat /tmp/restorecheck/db-*.sql.gz | tail -1                     # "-- Dump completed on ..."
sudo rm -rf /tmp/restorecheck
```

### 5.4 Restoring

Restoring overwrites the live data. Stop the deploy timer first.

```bash
sudo systemctl stop portfolio-deploy.timer
sudo -u deploy -H rclone copy r2crypt:db-YYYY-MM-DD-HHMM.sql.gz /tmp/restore/
sudo -u deploy -H rclone copy r2crypt:files-YYYY-MM-DD-HHMM.tgz /tmp/restore/

# database
sudo zcat /tmp/restore/db-*.sql.gz | dcp exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot'

# uploads and CV files
sudo cat /tmp/restore/files-*.tgz | dcp exec -T backend tar xzf - -C /app

sudo rm -rf /tmp/restore
sudo systemctl start portfolio-deploy.timer
```

Then check the site, the CMS login (2FA comes back with the database) and a CV download.

---

## 6. GitHub tokens

All read-only. Nothing on the server can write to GitHub.

| Token | Type | Scope | Used by | Vault key |
| --- | --- | --- | --- | --- |
| Deploy | fine-grained | this repo: Contents read, Actions read | `deploy`: git fetch, API query for the latest green run | `vault_deploy_github_token` |
| Registry | classic | `read:packages` | `deploy`: pulling images from ghcr.io | `vault_deploy_ghcr_token` |
| Changelog | fine-grained | this repo: Contents read | backend: `/api/changelog` and `/api/trash` | `GITHUB_TOKEN` in `vault_app_env` |

**When a token expires, deploys (or the changelog) stop without an alert.** Renew a week before. create a new token with the same scope, update the vault, run the playbook (then `dcp up -d backend` for the changelog token), check that it works, and revoke the old one.

**Making the repository private:**

1. Make both packages private (Package settings → Change visibility). Otherwise the backend source stays public through its image. Check that **Manage Actions access** still lists the repo.
2. Check the pull as `deploy`:
   ```bash
   sudo -u deploy -H docker pull ghcr.io/andriguez/portfolio-caddy:$(sudo -u deploy cat /srv/portfolio/deploy/.deployed | cut -d= -f2)
   ```
3. Change the repository's visibility, then watch one full deploy.

---

## 7. Monitoring

- An external uptime monitor checks `https://andriguez.dev` and `/api/vfs`, and emails on downtime.
- A heartbeat monitor expects the nightly backup's ping and alerts when it doesn't arrive.
- A failed deploy does not take the site down, so neither monitor notices it: check `sudo journalctl -u portfolio-deploy` when a change doesn't show up.
- From outside, `nmap -p 22,3306,8000 <server IP>` should show all three closed or filtered.

---

## 8. Troubleshooting

| Problem | Where to look |
| --- | --- |
| Site down | `dcp ps`, then `dcp logs --tail=100 <service>` |
| A change doesn't show up | `sudo journalctl -u portfolio-deploy -n 50`; is CI fully green, including `publish`? |
| Backup didn't run | `tail /srv/backups/backup.log`; `sudo journalctl -u cron --since today` |
| Locked out of SSH | Is the tunnel on? `ping 10.8.0.1`. Otherwise Hetzner Cloud → the server → **Console** (web terminal, no SSH needed) |
| `admin.andriguez.dev` doesn't resolve at home | The router blocks DNS answers with private addresses. Add `DNS = 1.1.1.1` under `[Interface]` in the device's tunnel config |
| Admin site gives 404 with the tunnel on | Caddy doesn't see the tunnel address; check `sudo wg show` for a recent handshake |
| Files owned by the wrong user | `sudo find /srv/portfolio /srv/backups ! -user deploy` should print nothing |
| Server differs from the playbook | `ansible-playbook -i inventory.ini site.yml --check --diff -K -J` |

---

## 9. Maintenance notes

### Pinned versions to review periodically

- rclone: `app_rclone_version` and `app_rclone_sha256` in `ansible/roles/app/defaults/main.yml`
- the xcaddy Cloudflare plugin version in `deploy/caddy/Dockerfile`
- the Docker apt key checksum in `ansible/roles/docker/tasks/main.yml`

GitHub Actions, Docker base images, the MySQL image and the npm and pip dependencies are updated through Dependabot.

### Accepted risks

- `deploy` is in the `docker` group, which is root-equivalent. Compensating controls: no login, no sudo, only reachable through the services it runs; hardened containers (dropped capabilities, read-only, no-new-privileges).