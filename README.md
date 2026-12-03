# andriguez.dev

An interactive portfolio that looks like a retro terminal, with a second mode styled as a desktop file explorer. Both modes show the same content, which is managed through a small CMS behind two-factor login.

**Live:** https://andriguez.dev

<img width="900" height="864" alt="portfolio_showcase_low" src="https://github.com/user-attachments/assets/66f625b3-f7a7-4ccb-be3f-c126ce181b04" />

## Contents

- [What it does](#what-it-does)
- [Architecture](#architecture)
- [Tech stack](#tech-stack)
- [Running it locally](#running-it-locally)
- [Tests](#tests)
- [Security decisions](#security-decisions)
- [CI/CD](#cicd)
- [Project structure](#project-structure)
- [Known issues and next steps](#known-issues-and-next-steps)

## What it does

- **CLI mode:** type commands like `ls`, `cd`, `cat`, `cv`, `links` and `contact`, with a few extras behind `help --extra`. Paths, Tab completion and command history work as in a real shell, and output is rendered as formatted pages, not raw text.
- **GUI mode:** the same content as folders and files in a file-explorer window, with a tree view, grid and list views, search, and a detail panel. Switch between the modes with `switch-int` or the toggle in the corner.
- **Content as a virtual file system:** folders are topics, files are pages. Everything is stored in MySQL and edited through the CMS, so new write-ups don't need a redeploy.
- **Generated files:** `changelog.md` shows this repository's release notes, and the trash lists files that were deleted in the git history, with secret-looking lines redacted.
- **Light and dark themes**, remembered per browser.
- **CMS:** an admin panel to create, edit, move and delete pages, upload images and CVs, and manage links. It's protected by a password plus TOTP two-factor authentication, and only reachable through a WireGuard tunnel.

## Architecture

```mermaid
flowchart LR
    Visitor -->|HTTPS| Caddy
    Admin["Admin, through WireGuard"] -->|HTTPS, admin.andriguez.dev| Caddy
    Caddy -->|static files| Frontend["React frontend (built into the Caddy image)"]
    Caddy -->|/api, /uploads| API["FastAPI backend"]
    API --> DB[(MySQL)]
    API --> Files["uploads and CV files"]
    API -->|changelog, trash| GH["GitHub API"]
    Backup["backup.sh (nightly and before each deploy)"] --> DB
    Backup --> Files
    Backup -->|rclone crypt| R2[("Cloudflare R2, encrypted")]
```

- **Caddy** terminates TLS, sets the security headers, serves the built frontend and forwards `/api` and `/uploads` to the backend. It is the only container with published ports.
- **FastAPI** serves the content API and the CMS endpoints, and handles authentication.
- **MySQL** stores the content tree, CV metadata and the 2FA data. It is only reachable on the internal Docker network.
- Everything runs with **Docker Compose** on a single Hetzner VPS. SSH and the admin site are only reachable through **WireGuard**.
- The server is configured with **Ansible** (roles for base packages, SSH, firewall, Docker, WireGuard and the app; secrets in ansible-vault, kept out of the repository).

## Tech stack

| Layer | Technology |
| --- | --- |
| Frontend | React, TypeScript, Vite, React Router, DOMPurify |
| Backend | Python, FastAPI, SQLAlchemy, Alembic, pydantic, slowapi, pyotp, bcrypt |
| Database | MySQL |
| Infrastructure | Docker Compose, Caddy, Ubuntu on Hetzner, WireGuard, Ansible, Cloudflare (DNS, R2) |
| CI/CD | GitHub Actions (ruff, ESLint, `pip-audit`, `npm audit`, gitleaks, migration check, pytest, Vitest, Docker builds), GitHub Container Registry, a pull-based systemd timer on the server |

## Running it locally

**Requirements:** Docker with Docker Compose, Node.js and npm (for frontend development), and optionally Python with a virtual environment (to run the backend tests outside Docker).

```bash
git clone https://github.com/andriguez/portfolio.git
cd portfolio/deploy

# 1. Create your local settings from the example and fill in your own values
cp .env.example .env

# 2. Start the database and the backend; migrations run when the backend starts
docker compose -f docker-compose.dev.yml up --build
```

The compose file starts the backend and the database only. Start the frontend dev server in a second terminal:

```bash
cd frontend
npm ci
npm run dev
```

- The site runs at the address Vite prints (by default `http://localhost:5173`).
- To set the admin password, create a bcrypt hash with `docker run --rm -it caddy:2 caddy hash-password` and put it in `deploy/.env` as `ADMIN_PASSWORD_HASH='...'` (single quotes, because the hash contains `$` signs).
- The CMS is at `/admin`. Locally you can log in with the password only; 2FA can be enrolled from the CMS.
- The root folder of the content tree is created automatically on first start.

**Creating a migration** after changing a model (from `deploy/`, with the backend folder mounted so the file lands in the repo):

```bash
docker compose -f docker-compose.dev.yml run --rm -v "$(pwd)/../backend:/app" backend \
  alembic revision --autogenerate -m "describe the change"
```

## Tests

**Backend** (pytest with FastAPI's `TestClient`, against a throwaway in-memory SQLite database):

```bash
cd backend
pip install -r requirements-dev.txt
pytest -v
```

The auth suite covers the security claims below:

- a wrong password is refused (401);
- after 2FA is set up, the password alone gives only a pending token, and `/api/me` refuses it, even when the pending token is presented as an access token;
- password plus a valid TOTP code gives full access;
- a TOTP code can't be replayed;
- a recovery code works exactly once, and using one doesn't burn the others;
- the 6th login attempt within a minute is rate-limited (429).

**Frontend** (Vitest, for the pure path and parsing helpers such as `resolvePath` and `tokenize`):

```bash
cd frontend
npm ci
npm test
```

Both suites run in CI on every push and pull request.

## Security decisions

**Authentication**
- Admin login is a password check followed by a TOTP code (two-factor), with one-time recovery codes.
- Passwords and recovery codes are hashed with bcrypt; the TOTP secret is stored encrypted.
- After the password step, the browser only gets a short-lived `pending_2fa` cookie, scoped to `/api/login`, so it is never sent to the rest of the API. Full access needs the second step.
- Session tokens are JWTs in `HttpOnly`, `Secure`, `SameSite=Lax` cookies, so page scripts can't read them.
- TOTP codes are single-use (replay protection).
- In development, when no 2FA is enrolled, the password alone is accepted. In production, 2FA has been enrolled since launch.

**Abuse protection**
- Login is rate-limited to 5 attempts per minute **per visitor IP**. The backend trusts the proxy headers from Caddy so each visitor gets their own limit; this is safe because the backend port is not published.

**Input handling**
- Page content is stored as HTML and sanitised with DOMPurify before rendering.
- Uploads are checked by their file signature (magic bytes), not just by extension or MIME type.
- Slugs are validated (`^[a-zA-Z0-9_-]+$`), unique per folder (database constraint), and reserved names like `cv` and `trash` can't be used in the root. Moves that would put a folder inside itself are refused, and the root can't be renamed, moved or deleted.

**HTTP hardening (Caddy)**
- HSTS, a Content-Security-Policy, `X-Frame-Options: SAMEORIGIN` with `frame-ancestors 'self'` (other sites can't embed the site in a frame, preventing clickjacking; the CV viewer needs same-origin frames), `Permissions-Policy`, `Referrer-Policy`, `X-Content-Type-Options: nosniff` and `Cross-Origin-Opener-Policy`.
- The `Server` header from the backend is removed, and unknown sensitive paths such as `/.env` and `/.git/` return real 404s.
- Hashed static assets are cached long-term; CV downloads are served with `Cache-Control: no-store`.

**Access**
- SSH and the CMS are only reachable through a WireGuard tunnel. The admin lives on `admin.andriguez.dev`, which resolves to the tunnel address and gets its TLS certificate through a Cloudflare DNS challenge. On the public site, the admin, login and 2FA routes and every write to the API return 404.
- SSH accepts keys only: no passwords, no root login, no X11 forwarding.
- Deploys and backups run as a dedicated `deploy` service account with no password, no login shell and no sudo. My own admin account is not in the `docker` group, so Docker access needs sudo.

**Containers and infrastructure**
- Only Caddy publishes ports; MySQL and the backend are on the internal Docker network.
- The backend and Caddy containers run with a read-only root file system, all Linux capabilities dropped (Caddy keeps only the one to bind ports 80/443) and `no-new-privileges`. Container logs are size-limited.
- Secrets live in a `.env` file that is not in the repository; gitleaks scans every commit in CI.
- Dependencies are audited in CI (`pip-audit`, `npm audit`) and updated through Dependabot.

**Supply chain (CI/CD)**
- GitHub Actions are pinned to commit SHAs and base images to digests, so a moved tag can't change what runs.
- The workflow token is read-only by default; only the publish job may push images.
- The server pulls images instead of CI pushing to it, so GitHub holds no credentials for the server. The server's GitHub tokens are read-only.

**Backups**
- A nightly cron job, and every deploy, dumps the database and archives the uploads, then copies both to Cloudflare R2 through an **rclone crypt** remote, so file contents and names are encrypted before they leave the server.
- Copies are kept for 14 days on the server and in R2 (a bucket lifecycle rule).
- A heartbeat monitor alerts when the nightly backup doesn't report in.

## CI/CD

Every push and pull request runs lint, dependency audits, migration checks, tests (Vitest and pytest), secret scanning (gitleaks) and Docker builds.

On `main`, once every check passes, CI builds two images and pushes them to GitHub Container Registry, tagged with the commit SHA:

- `portfolio-backend`: the FastAPI app
- `portfolio-caddy`: Caddy with the built frontend and the Caddyfile included

```mermaid
flowchart LR
    Push["push to main"] --> CI["GitHub Actions: lint, audits, tests, gitleaks, builds"]
    CI -->|all green| GHCR["ghcr.io: backend + caddy images, tagged by commit"]
    Timer["systemd timer on the server, every 5 min"] -->|newest green commit?| CI
    Timer -->|pull, backup, restart| GHCR
```

The server pulls these images itself. A systemd timer checks every 5 minutes for the newest green commit on `main`, takes a backup, and restarts the stack on those images. The server never builds anything, and no inbound connection is needed.

Why pull-based: a webhook or SSH push from CI would need an open inbound route and a deploy credential stored in GitHub. With pulling, the server only runs images that passed CI, and GitHub holds no access to the server.

## Project structure

```
frontend/            React + TypeScript app (CLI mode, GUI mode, CMS)
backend/
  app/               FastAPI app: routers, models, schemas, auth
  migrations/        Alembic migrations
  tests/             pytest suite
deploy/              Docker Compose files, Caddyfile and Caddy image, deploy.sh, backup.sh
ansible/             server configuration: playbook, roles and variables
docs/                DEPLOY.md (operations runbook)
.github/             CI workflow and Dependabot
```

## Known issues and next steps

**Known issues**
- GUI search matches names only, not page content.
- An accessibility pass (keyboard navigation, focus states, contrast) is still to do.

**Next**
- **aeon:** a separate, self-defending security system that the portfolio will connect to (rate rules, metrics, honeypot).

## Acknowledgements

I designed this project and made its architecture, design and security decisions. I used Claude (Anthropic) as an assistant along the way: to explain tools that were new to me, suggest implementations, review my code and help with debugging. Everything that went into the repository I reviewed, adapted where needed, and tested myself.

## License

No license: all rights reserved. You're welcome to read the code and learn from it, but please don't reuse it as your own.