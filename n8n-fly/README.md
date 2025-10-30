# n8n on Fly.io (standalone)

This folder lets you deploy just the n8n service to Fly.io using the official image, with a persistent volume for `/home/node/.n8n`.

## What it includes
- `Dockerfile`: uses `n8nio/n8n:latest` and exposes port 5678
- `fly.toml`: Fly app config with volume mount and env placeholders

## Prereqs
- Fly CLI logged in: `fly auth login`
- A Postgres database reachable from Fly (Fly Postgres app or external)

## Configure
1. Edit `fly.toml`:
   - Set `app` to a unique name
   - Set `primary_region` (e.g., `cdg`)
   - Update `[env]` database values to point to your DB
   - Set `WEBHOOK_URL` if you use external webhooks
   - Set `OLLAMA_HOST` if you call an Ollama endpoint

2. Create the volume (name must match `source = "n8n_data"`):

```sh
fly volumes create n8n_data --size 10 --region cdg
```

3. Set secrets (recommended rather than keeping them in `fly.toml`):

```sh
fly secrets set \
  POSTGRES_USER=... \
  POSTGRES_PASSWORD=... \
  POSTGRES_DB=... \
  N8N_ENCRYPTION_KEY=... \
  N8N_USER_MANAGEMENT_JWT_SECRET=... \
  WEBHOOK_URL=... \
  OLLAMA_HOST=...
```

You can also set `N8N_BASIC_AUTH_ACTIVE=true` and provide `N8N_BASIC_AUTH_USER` and `N8N_BASIC_AUTH_PASSWORD`.

## Deploy
From this folder:

```sh
fly deploy
```

Or initially:

```sh
fly launch --copy-config --now
```

## Notes
- Internal port is 5678; Fly exposes HTTPS by default.
- If your Postgres is another Fly app, set `DB_POSTGRESDB_HOST` to that app's private DNS, e.g., `my-postgres.internal`.
- Import demo data by running the n8n CLI once (optional). Example:

```sh
fly ssh console -C "n8n import:workflow --input /data"
```

Upload files to `/home/node/.n8n` or mount another volume if needed.
