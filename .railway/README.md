# Railway

Everything Tag runs on Railway is declared in [`railway.ts`](railway.ts) (Railway Infrastructure as Code). See [MVP Tech Spec §2 and §9.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

| Resource | What | Source |
|---|---|---|
| `api` | Hono API, health check `GET /v1/health`. Pre-deploy runs migrations, and the seed outside production (`PRODUCTION_ENVIRONMENT_ID`). Sign-in variables (`BETTER_AUTH_*`, `APPLE_*`, `GOOGLE_*`, `WEB_ORIGINS`) are listed in [`services/api/README.md`](../services/api/README.md#environment) | `services/api`, `db` |
| `web` | Placeholder until SAH-64 | `placeholder.Dockerfile` |
| `pipeline-worker` | Jobs worker, health check `GET /health` on the private network | `services/pipeline/Dockerfile` |
| `img` | Read-only image proxy in front of the `images` bucket (buckets can't be public), health check `GET /health`. Cloudflare's free CDN fronts it on `img.<domain>`. Uses the bucket's read-only credentials | `services/pipeline/Dockerfile` |
| `pipeline-cron` | Cron at 07:00 UTC that enqueues scheduled jobs | `services/pipeline/Dockerfile` |
| `admin` | Admin app (Streamlit), health check `GET /_stcore/health`. Google sign-in and allowlist from `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `ADMIN_ALLOWED_EMAILS` | `services/pipeline/Dockerfile` |
| `postgres` | Postgres, private networking only | — |
| `images` | Object Storage bucket for product photos. `pipeline-worker` writes it with the bucket's credentials | — |
| `backups` | Private Object Storage bucket for nightly database backups, kept 14 days (see [Backups](../services/pipeline/README.md#backups)). Holds personal data: only `pipeline-worker` gets its credentials | — |

Every service deploys from `main` to `production`. Each PR gets its own environment, cloned from `production`. Watch patterns decide which services a change redeploys.

## Change the infrastructure

Railway does not read `.railway/` on deploy. Changes take effect only when someone applies them:

```bash
pnpm install
railway login
railway link --project tag --environment production
railway config plan
railway config apply
```

`plan` is read-only. Review it in the PR, then run `apply` after merge. Applies that delete anything need `--confirm-destructive`.

Variables are managed by this file. Values come from Railway references (such as `db.env.DATABASE_URL`), `preserve()`, or a Railway generator such as `api.BETTER_AUTH_SECRET`'s `${{secret(48)}}` with `preserveExisting` (generated on the first apply, then kept); secret values are never written here. Set secrets in Railway → service → Variables, and declare them as `preserve()` so `apply` keeps them.

## Set outside this file

- Railway-generated domains for `api`, `web`, `admin` and `img` (`railway domain --service <name>`). Custom domains wait for a root domain.
- Project settings: PR environments and Focused PR environments.
- Spending limits and alerts, set by Sahil only.
