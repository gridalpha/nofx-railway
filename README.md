# nofx-railway

Railway deployment wrapper for [NOFX](https://github.com/NoFxAiOS/nofx) — an
open-source AI trading terminal where the strategy is a language model.

It builds one image from upstream's two published images (the Go backend and the
nginx image holding the built React bundle) and adds an entrypoint suited to a
platform that recreates the container on every deploy.

## Why this exists

Upstream ships `Dockerfile.railway` and `railway/start.sh`. Three things in that
script do not survive a redeploy:

| Upstream | Here |
|---|---|
| `RSA_PRIVATE_KEY` and `DATA_ENCRYPTION_KEY` regenerated on every boot | `DATA_ENCRYPTION_KEY` derived deterministically from `NOFX_ENCRYPTION_SECRET`; RSA key persisted on the volume |
| ends in `tail -f /dev/null`, so a dead backend still reads healthy | backend is the foreground process; health check goes through nginx to `/api/health` |
| nginx forwards neither `X-Forwarded-For` nor `X-Forwarded-Proto` | both forwarded, XFF collapsed to its leftmost (real client) entry |

The first is the one that matters: `DATA_ENCRYPTION_KEY` is the AES-256-GCM key
for exchange API credentials at rest, so a fresh key on each deploy makes every
stored credential permanently undecryptable — silently, on a green deployment.

## Variables

| Variable | Required | Notes |
|---|---|---|
| `JWT_SECRET` | yes | 32+ bytes of random text. Signs sessions — rotating it logs everyone out. |
| `NOFX_ENCRYPTION_SECRET` | yes | Any stable random string. `DATA_ENCRYPTION_KEY` is derived from it as base64(sha256). |
| `DB_HOST` `DB_PORT` `DB_USER` `DB_PASSWORD` `DB_NAME` | yes | PostgreSQL connection. |
| `DB_SSLMODE` | no | Defaults to the app's `disable`. |
| `DB_TYPE` | no | Baked as `postgres`. Set `sqlite` to keep the database on the volume instead. |
| `PORT` | no | Set by Railway; nginx listens on it. |
| `TRANSPORT_ENCRYPTION` | no | `true` makes the browser encrypt exchange API keys to the server's RSA public key before sending. Needs HTTPS, which Railway always provides. |
| `DATA_ENCRYPTION_KEY` | no | Override. Supply your own key instead of deriving one. |
| `RSA_PRIVATE_KEY` | no | Override. PEM, `\n` for newlines. |

## Volume

Mount one at `/app/data`. It holds the RSA private key, and — because Railway
will not run two deployments mounted to the same service — it is also what stops
a redeploy from briefly running two trading runtimes against the same exchange
accounts.

## Replicas

One. `LoadTradersFromStore` auto-starts every trader marked running, in-process,
with no leader election: a second replica places every order twice.

## Licence

NOFX is AGPL-3.0. This repo carries only Railway packaging.
