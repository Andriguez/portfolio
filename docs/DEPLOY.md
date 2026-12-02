# Deploying and running andriguez.dev
 
How the production server is set up, how changes reach it, and how backups work. Commands assume Ubuntu on a Hetzner VPS, the user, and the repository at `/srv/portfolio`.
 
## Ground rules
 
- **Changes go one way: PC → GitHub → server.** Never edit files on the server by hand. Everything that changes the server goes through the repository and `deploy/deploy.sh`, so the site can always be rebuilt from the repo, `deploy/.env` and the latest backup.
- **Secrets never go in the repo.** They live only in `/srv/portfolio/deploy/.env` on the server and in the password manager.
| What | Where |
| --- | --- |
| Repository | `/srv/portfolio` |
| Compose files, Caddyfile, scripts | `/srv/portfolio/deploy/` |
| Secrets | `/srv/portfolio/deploy/.env` (mode `600`) |
| Local backups and the backup log | `/srv/backups/` |
| Off-site backups | Cloudflare R2, through the `r2crypt:` rclone remote |
 
All `docker compose` commands below are run from `/srv/portfolio/deploy`.
 
---
 
## 1. One-time server setup
 
### 1.1 Firewall
 
Allow SSH and web traffic, then turn the firewall on. **Allow SSH before enabling it**, or you lock yourself out.
 
```bash
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
sudo ufw status verbose
```
 
Docker writes its own firewall rules for published ports, which bypass ufw. That's fine here because only Caddy publishes ports (80 and 443); MySQL and the backend are only on the internal Docker network.

SSH is only open to the internet during the first setup. Section 1.9 moves it behind WireGuard and removes the public `OpenSSH` rule.
 
### 1.2 Automatic security updates and fail2ban
 
```bash
sudo apt install -y unattended-upgrades fail2ban
sudo dpkg-reconfigure -plow unattended-upgrades   # answer "Yes" to enable automatic updates
```
 
- `unattended-upgrades` installs security updates every day.
- `fail2ban` blocks IP addresses after repeated failed SSH logins.
### 1.3 Swap
 
A small VPS can run out of memory while building images. A 2 GB swap file prevents crashes:
 
```bash
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab   # keep it after a reboot
free -h                                                       # check: Swap shows 2.0Gi
```
 
### 1.4 Docker
 
```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker <user>      # run docker without sudo
```
 
Log out and back in for the group change to take effect, then check with `docker ps`.
 
### 1.5 Access to the repository (deploy key)
 
The server pulls the repository with its own SSH key, which has read-only access to this one repo.
 
```bash
ssh-keygen -t ed25519 -f ~/.ssh/deploy_key -N ""
chmod 600 ~/.ssh/deploy_key
cat ~/.ssh/deploy_key.pub        # add this on GitHub: repo → Settings → Deploy keys (read-only)
```
 
Tell SSH to use that key for GitHub:
 
```bash
cat >> ~/.ssh/config <<'EOF'
Host github.com
    IdentityFile ~/.ssh/deploy_key
    IdentitiesOnly yes
EOF
```
 
Clone the repository:
 
```bash
sudo mkdir -p /srv/portfolio
sudo chown <user>: /srv/portfolio
git clone git@github.com:Andriguez/portfolio.git /srv/portfolio
```
 
### 1.6 Secrets (`deploy/.env`)
 
Create the file with strict permissions **before** writing anything into it:
 
```bash
cd /srv/portfolio/deploy
umask 077 && touch .env && chmod 600 .env
```
 
Generate the secrets. Each line creates a random value and appends it to `.env`:
 
```bash
echo "MYSQL_ROOT_PASSWORD=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" >> .env
echo "MYSQL_PASSWORD=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" >> .env
echo "JWT_SECRET=$(python3 -c 'import secrets; print(secrets.token_urlsafe(48))')" >> .env
echo "TOTP_ENC_KEY=$(python3 -c 'import base64,os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())')" >> .env
echo "COOKIE_SECURE=true" >> .env
echo "GITHUB_REPO=Andriguez/portfolio" >> .env
```
 
| Setting | What it's for |
| --- | --- |
| `MYSQL_ROOT_PASSWORD`, `MYSQL_PASSWORD` | Database passwords; the MySQL container creates its users from these on first start. |
| `JWT_SECRET` | Signs the login tokens. Changing it logs everyone out. |
| `TOTP_ENC_KEY` | Encrypts the stored 2FA secret. **Changing it means enrolling 2FA again.** |
| `COOKIE_SECURE` | Login cookies are only sent over HTTPS. Must be `true` in production. |
| `GITHUB_REPO`, `GITHUB_TOKEN` | Used by the backend to read data from GitHub (the trash feature). |
 
Add the GitHub token by hand (`nano .env`). Use a **fine-grained token** with read-only access to this repository's contents:
 
```
GITHUB_TOKEN='...'
```
 
### 1.7 Admin password
 
Create a bcrypt hash of the admin password. Caddy's image has a tool for it, so nothing extra needs installing:
 
```bash
docker run --rm -it caddy:2 caddy hash-password
```
 
Type the password twice, then add the hash to `.env` (`nano .env`), **in single quotes**:
 
```
ADMIN_PASSWORD_HASH='$2a$14$...'
```
 
The single quotes matter: a bcrypt hash contains `$` signs, which would otherwise be read as variables.
 
Save every value from `.env` in the password manager. Then check that Compose can read everything:
 
```bash
docker compose -f docker-compose.prod.yml config -q   # no output means OK
```
 
### 1.8 First start
 
<!-- TODO: frontend/dist is built on the PC and copied with scp, next step is to do it through the CI -->
 
```bash
mkdir -p /srv/portfolio/frontend/dist     # Caddy serves the built frontend from here
cd /srv/portfolio/deploy
./deploy.sh
```
 
Then:
 
1. Open `https://andriguez.dev` and check that the site loads (Caddy gets the TLS certificate automatically on first start).
2. Log in at `/admin` with the admin password.
3. **Enroll 2FA right away** from the CMS, and store the recovery codes in the password manager, not on your phone.
---

### 1.9 WireGuard: private access for SSH and the admin

SSH and the CMS are only reachable through a WireGuard tunnel. The public site keeps working for everyone; the admin, login and 2FA routes and every write to the API return 404 there.

| Device | Tunnel address |
| --- | --- |
| Server | `10.8.0.1` |
| PC | `10.8.0.2` |
| Phone | `10.8.0.3` |

**Server setup.** Generate the keys directly in `/etc/wireguard`, readable only by root:

```bash
sudo -i
cd /etc/wireguard
umask 077
wg genkey | tee server.key | wg pubkey > server.pub
printf '[Interface]\nAddress = 10.8.0.1/24\nListenPort = 51820\nPrivateKey = %s\n' "$(cat server.key)" > wg0.conf
chmod 600 wg0.conf server.key
exit

sudo systemctl enable --now wg-quick@wg0
sudo ufw allow 51820/udp
sudo wg show
```

In the Hetzner Cloud firewall, allow inbound **UDP 51820**.

**Adding a device.** Every device gets its own keys and address; never copy a config from one device to another.

1. In the WireGuard app: **Add empty tunnel** (PC) or **Create from scratch** (phone). The app generates the device's private key.
2. Fill in the config, using the server's public key (`sudo cat /etc/wireguard/server.pub`):

   ```ini
   [Interface]
   PrivateKey = (generated by the app)
   Address = 10.8.0.2/32

   [Peer]
   PublicKey = <server public key>
   Endpoint = <server public IP>:51820
   AllowedIPs = 10.8.0.1/32
   PersistentKeepalive = 25
   ```

   `AllowedIPs = 10.8.0.1/32` sends only traffic for the server through the tunnel; the rest of the device's internet traffic is unaffected.
3. Add the device on the server, with its public key from the app:

   ```bash
   DEVICE_KEY='<device public key>'
   printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.8.0.2/32\n' "$DEVICE_KEY" | sudo tee -a /etc/wireguard/wg0.conf > /dev/null
   sudo systemctl restart wg-quick@wg0
   ```
4. Activate the tunnel and check: `ping 10.8.0.1` from the device, and a recent `latest handshake` for it in `sudo wg show`.

**SSH through the tunnel.** On the PC, in `~/.ssh/config`:

```
Host vps-wg
    HostName 10.8.0.1
    User andi
    IdentityFile ~/.ssh/<key file>
```

Then `ssh vps-wg`.

**Closing public SSH.** Keep one SSH session open while doing this, so a mistake can be undone:

```bash
systemctl is-enabled wg-quick@wg0                    # must say "enabled"
sudo ufw allow in on wg0 to any port 22 proto tcp
sudo ufw delete allow OpenSSH
sudo ufw status verbose
```

Check that `ssh vps-wg` works in a new window, and that SSH to the public IP times out with the tunnel off. Then remove the inbound TCP 22 rule from the Hetzner Cloud firewall too.

**The admin site.** The CMS is at `https://admin.andriguez.dev`:

- **DNS:** an `A` record for `admin` pointing to `10.8.0.1`, with the proxy **off** (grey cloud). The address only exists inside the tunnel.
- **Certificate:** Let's Encrypt can't reach a private address, so Caddy proves ownership through a DNS record instead. Caddy is built with the Cloudflare DNS plugin (`deploy/caddy/Dockerfile`) and uses `CLOUDFLARE_API_TOKEN` from `.env`, a token that can only edit DNS for `andriguez.dev`.
- **Access:** the admin site block answers only requests from `10.8.0.0/24`; anything else gets a 404.

**Removing a device** (for example a lost phone): delete its `[Peer]` block from `/etc/wireguard/wg0.conf`, then `sudo systemctl restart wg-quick@wg0`. The other devices are not affected.

**Getting back in if the tunnel breaks:** Hetzner Cloud → the server → **Console** opens a web terminal that doesn't need SSH. From there, check `sudo systemctl status wg-quick@wg0` and `sudo wg show`, or temporarily allow SSH again with `sudo ufw allow OpenSSH`.
 
## 2. Continuous deployment

### How it works
1. CI (on `main`, after all checks pass) pushes
   `ghcr.io/andriguez/portfolio-backend:<sha>` and `ghcr.io/andriguez/portfolio-caddy:<sha>`.
2. `portfolio-deploy.timer` runs `deploy/deploy.sh` every 5 minutes.
3. The script asks the GitHub API for the newest successful CI run on `main`. If that commit is already deployed, it exits.
4. Otherwise it: checks out that commit (so the compose file matches the images), pulls the images, runs `backup.sh`, writes the SHA to `deploy/.deployed`, and runs `docker compose up -d --wait`.
5. If the backend healthcheck does not pass, the unit fails. The failed commit is not retried: fix forward with a new push, or roll back manually.

The packages on ghcr.io are public, so the server pulls without credentials.

### First-time setup
```bash
sudo apt install -y jq
cd ~/portfolio && git pull --ff-only
./deploy/deploy.sh                      # first deploy, by hand
sudo cp <units> /etc/systemd/system/    # or create them as below
sudo systemctl daemon-reload
sudo systemctl enable --now portfolio-deploy.timer
```

`/etc/systemd/system/portfolio-deploy.service`
```ini
[Unit]
Description=Deploy newest green commit of andriguez.dev
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
User=<user>
ExecStart=/bin/bash /srv/portfolio/deploy/deploy.sh
TimeoutStartSec=15min
```

`/etc/systemd/system/portfolio-deploy.timer`
```ini
[Unit]
Description=Check for a new green commit every 5 minutes

[Timer]
OnCalendar=*:0/5
RandomizedDelaySec=30

[Install]
WantedBy=timers.target
```

### Day to day
| Task | Command |
|---|---|
| See the deploy log | `journalctl -u portfolio-deploy -n 50` |
| Follow a deploy live | `journalctl -fu portfolio-deploy` |
| Next timer run | `systemctl list-timers portfolio-deploy.timer` |
| Deploy now | `sudo systemctl start portfolio-deploy` |
| Roll back | `./deploy/deploy.sh <old-sha>` |
| Pause deploys | `sudo systemctl stop portfolio-deploy.timer` |
| Compose commands | `dcp ps`, `dcp logs backend` (alias below) |

```bash
alias dcp='docker compose --env-file /srv/portfolio/deploy/.env --env-file /srv/portfolio/deploy/.deployed -f /srv/portfolio/deploy/docker-compose.prod.yml'
```

### Notes
- A rollback restores the code, **not the database**. If a migration ran, restore from the backup taken right before the deploy.
- Images older than 7 days are pruned, so recent SHAs can be rolled back to quickly. Older ones are pulled again from ghcr.io.
- New ghcr.io packages start out private. If an image is ever renamed, set the new package to Public and link it to the repo. 
Check afterwards:
 
```bash
docker compose -f docker-compose.prod.yml ps        # every service "Up"
docker compose -f docker-compose.prod.yml logs --tail=50 backend
```
 
---
 
## 3. Caddy (web server and TLS)
 
Caddy's config is `deploy/caddy/Caddyfile`. Change it in the repo and deploy; use these commands to check and apply it on the server:
 
```bash
cd /srv/portfolio/deploy
 
# show the config Caddy is actually using
docker compose -f docker-compose.prod.yml exec caddy cat /etc/caddy/Caddyfile
 
# check it for errors before applying
docker compose -f docker-compose.prod.yml exec caddy caddy validate --config /etc/caddy/Caddyfile
 
# apply it without downtime
docker compose -f docker-compose.prod.yml exec caddy caddy reload --config /etc/caddy/Caddyfile
 
# if a reload doesn't pick up the change, recreate the container
docker compose -f docker-compose.prod.yml up -d --force-recreate caddy
```
 
To tidy the Caddyfile's formatting, run `caddy fmt` on the PC and commit the result, rather than formatting it on the server.
 
Check the headers from outside after any change:
 
```bash
curl -sI https://andriguez.dev/ | grep -iE 'strict-transport|content-security|x-frame|permissions-policy'
curl -sI https://andriguez.dev/.env | head -1      # should be 404
```
 
---
 
## 4. Backups
 
### 4.1 What happens
 
Every night, `deploy/backup.sh`:
 
1. dumps the database (`mysqldump`) and archives the uploads and CV files;
2. checks the archives;
3. copies them to Cloudflare R2 through the **`r2crypt:`** remote, which encrypts file contents and names before upload;
4. deletes copies older than 14 days.
### 4.2 Setup
 
**Folder for local backups:**
 
```bash
sudo mkdir -p /srv/backups
sudo chown <user>:<user> /srv/backups
chmod 700 /srv/backups
```
 
**rclone** (installed from rclone.org, because the Ubuntu package is older):
 
```bash
curl https://rclone.org/install.sh | sudo bash
rclone config
```
 
In `rclone config`, create two remotes:
 
1. **`re-cloudflare`**: type S3, provider Cloudflare, with an R2 API token that can only access the `<bucket>` bucket.
2. **`r2crypt`**: type `crypt`, wrapping `re-cloudflare:<bucket>`, with file-name encryption on. Save **both crypt passwords** in the password manager. Without them, the backups can't be read.
Check:
 
```bash
rclone lsd re-cloudflare:                         # the bucket is listed
rclone lsl r2crypt: | tail -n 5                   # readable names = decryption works
```
 
**Cron job:** `crontab -e` as <user> (not root, so rclone finds its config), and add:
 
```
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
15 3 * * * /bin/bash /srv/portfolio/deploy/backup.sh >> /srv/backups/backup.log 2>&1
```
 
- `PATH` because cron starts with an almost empty environment.
- `/bin/bash` so the job doesn't depend on the script's execute bit.
### 4.3 Checking that backups run
 
```bash
tail -n 20 /srv/backups/backup.log                       # last run ends with "done"
ls -l --time-style=full-iso /srv/backups | tail -n 3
rclone lsl r2crypt: | sort -k2,3 | tail -n 3             # the same files in R2
```
 
To run a backup by hand, the way cron does:
 
```bash
env -i HOME=/home/<user> PATH=/usr/bin:/bin /bin/bash /srv/portfolio/deploy/backup.sh
```
 
### 4.4 Restoring a backup
 
<!-- TODO: check again after the restore test -->
 
1. Download a dump: `rclone copy r2crypt:db-YYYY-MM-DD-HHMM.sql.gz /tmp/restore/`
2. Check the archive: `gunzip -t /tmp/restore/db-*.sql.gz`
3. Load it into a **scratch** MySQL container (never the live one) and check the tables.
4. Restore uploads: `rclone copy r2crypt:files-YYYY-MM-DD-HHMM.tgz /tmp/restore/`, then unpack into the uploads volume.
---
 
## 5. Monitoring
 
- An external uptime monitor checks `https://andriguez.dev` and the API, and emails on downtime.
- To check the server from outside: `nmap -p 3306,8000 <server IP>` should show both ports closed.
---
 
## 6. Troubleshooting
 
| Problem | Where to look |
| --- | --- |
| Site down | `docker compose -f docker-compose.prod.yml ps`, then `logs --tail=100 <service>` |
| Backend errors | `docker compose -f docker-compose.prod.yml logs --tail=100 backend` |
| Backup didn't run | `tail /srv/backups/backup.log`; `grep CRON /var/log/syslog \| grep backup` |
| Locked out of SSH | Hetzner Cloud Console → server → Console (web terminal) |
| Locked out of SSH | Is the tunnel on? `ping 10.8.0.1`. Otherwise use the Hetzner Cloud Console (section 1.9) |
| `admin.andriguez.dev` doesn't resolve at home | The router blocks DNS answers with private addresses. Add `DNS = 1.1.1.1` under `[Interface]` in the device's tunnel config |
| Admin site gives 404 with the tunnel on | Caddy doesn't see the tunnel address; check `sudo wg show` for a recent handshake |
 
## 7. Server configuration (Ansible)

The server is described in `ansible/`: base packages and automatic updates, SSH hardening, ufw, Docker, WireGuard, and the app (service account, repo, `.env`, GitHub tokens, rclone, backup cron, deploy timer). Run it from WSL/Linux on the admin machine, over WireGuard:

```bash
cd ansible
ansible-playbook -i inventory.ini site.yml --check --diff -K -J   # preview
ansible-playbook -i inventory.ini site.yml --diff -K -J           # apply
```

`-K` asks for the sudo password, `-J` for the vault password.

### Secrets
Secrets live in `ansible/group_vars/all/vault.yml`, encrypted with ansible-vault. The file is **not** in the repo.

### Accounts
- `deploy`: service account. No password, no login shell, no sudo. Owns `/srv/portfolio` and `/srv/backups`, runs the deploy timer and the backup cron, member of `docker` (root-equivalent: accepted, see below).

```bash
alias dcp='sudo -u deploy docker compose --env-file /srv/portfolio/deploy/.env --env-file /srv/portfolio/deploy/.deployed -f /srv/portfolio/deploy/docker-compose.prod.yml'
```

### GitHub tokens
All read-only. Nothing on the server can write to GitHub.

| Token | Type | Scope | Used by |
|---|---|---|---|---|
| Deploy | fine-grained | this repo: Contents read, Actions read | `deploy`: git fetch, API query for the latest green run |
| Registry | classic | `read:packages` | `deploy`: pulling images from ghcr.io |
| Changelog | fine-grained | this repo: Contents read | backend: `/api/changelog` and `/api/trash` |

**When a token expires, deploys (or the changelog) stop without an alert.** To renew: create a new token with the same scope, update the vault, run the playbook, then `dcp up -d backend` for the changelog token. Revoke the old one.

The repo can be made private without changes. just verify the oull as `deploy` user.

### Pinned versions to review periodically
rclone (`rclone_version` + `rclone_sha256` in `roles/app/defaults`), the xcaddy Cloudflare plugin (Caddy Dockerfile), the Docker apt key checksum. Actions and base images are updated by Dependabot.

### Accepted risks
- `deploy` is in the `docker` group, which is root-equivalent. Compensating controls:
  no login, no sudo, only reachable through the services it runs; hardened containers (dropped capabilities, read-only, no-new-privileges).