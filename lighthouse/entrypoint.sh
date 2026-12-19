#!/bin/bash
set -m

MAX_RETRIES=10  # Maximum number of retries
RETRY_INTERVAL=5  # Time interval between retries in seconds
retry_count=0

echo "Starting lighthouse worker with target $LEPTOS_SITE_TARGET_ADDR" 
while [ $retry_count -lt $MAX_RETRIES ]; do
    response_code=$(curl -s -o /dev/null -w "%{http_code}" $LEPTOS_SITE_HEALTH_ADDR)
    
    if [ "$response_code" -eq 200 ]; then
        echo "Health check successful (HTTP 200)."
        break
    else
        echo "Health check returned HTTP $response_code. Retrying in $RETRY_INTERVAL seconds..."
        sleep $RETRY_INTERVAL
        retry_count=$((retry_count + 1))
    fi
done

if [ $retry_count -eq $MAX_RETRIES ]; then
    echo "Health check did not succeed after $MAX_RETRIES retries."
    exit 1
fi

lighthouse --output-path lighthouse.html --chrome-flags="--no-sandbox --disable-dev-shm-usage --headless" $LEPTOS_SITE_TARGET_ADDR --no-enable-error-reporting

# Upload to the site's internal ingest port with this pod's projected
# ServiceAccount token (audience jaydanhoward-ingest, rotated by the kubelet).
# There's no shared secret; see foster-server/src/ingest.rs.
token_file="${INGEST_TOKEN_FILE:-/var/run/secrets/jaydanhoward-ingest/token}"
curl --fail-with-body -sS -H "Authorization: Bearer $(cat "$token_file")" \
  "$LEPTOS_SITE_API_ADDR" --form 'file=@"/home/chrome/lighthouse.html"'

