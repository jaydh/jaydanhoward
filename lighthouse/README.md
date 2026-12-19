# Lighthouse CronJob image

Runs Lighthouse against the public site and uploads the HTML report, which the
site serves at `/lighthouse.html`. In the cluster it's the `jdh-lighthouse`
CronJob (homelab repo, `service/lighthouse.yaml`), every 10 minutes.

## Build

`Dockerfile` is the whole image (Debian, Chromium, Node.js, `lighthouse` from
npm, `entrypoint.sh`). CI (`.github/workflows/general.yml`, job "Push
Lighthouse Image") builds it with kaniko on pushes to `main` whenever this
directory changes, and pushes `lighthouse:<content hash>` and
`lighthouse:latest` to Harbor. The CronJob pulls `:latest`.

## Upload auth

The report goes to the site's internal ingest port (8002), which the
Cloudflare tunnel doesn't route and the network policy opens only to the
report jobs. The request carries the pod's projected ServiceAccount token
(audience `jaydanhoward-ingest`, rotated by the kubelet); the site checks it
with a TokenReview and accepts only the `jdh-lighthouse` ServiceAccount on
this route. There's no shared secret. See `foster-server/src/ingest.rs`.

## Environment variables

- `LEPTOS_SITE_TARGET_ADDR`: page to audit (default `https://jaydanhoward.com/about`)
- `LEPTOS_SITE_HEALTH_ADDR`: health check polled before auditing (default `https://jaydanhoward.com/health_check`)
- `LEPTOS_SITE_API_ADDR`: upload endpoint (default `http://jaydanhoward.service.svc.cluster.local:8002/api/lighthouse`)
- `INGEST_TOKEN_FILE`: projected token path (default `/var/run/secrets/jaydanhoward-ingest/token`)

## Run it now

Uploads only work from inside the cluster, so trigger the CronJob:

```bash
kubectl -n service create job --from=cronjob/jdh-lighthouse lighthouse-manual
```
