#!/usr/bin/env bash
# Run with bash tests/coolops-restart.sh on a Docker host.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
container=
image="coolops-sftp-restart-test:${fixture##*.}"
hostkeys=
cleanup() {
    if [[ -n "$container" ]]; then docker rm -f "$container" >/dev/null || true; fi
    if [[ -n "$hostkeys" ]]; then docker volume rm "$hostkeys" >/dev/null || true; fi
    docker image rm "$image" >/dev/null 2>&1 || true
    rm -r -- "$fixture"
}
trap cleanup EXIT

mkdir "$fixture/site"
printf '%s\n' 'retained fixture' > "$fixture/site/object.txt"
cat > "$fixture/accounts.json" <<'EOF'
{"version":1,"users":[{"user":"cdp-test","uid":1000,"gid":1000,"enabled":true,"keys":[]}]}
EOF
chmod 600 "$fixture/accounts.json"

docker build --quiet --build-arg "BASE_IMAGE=${BASE_IMAGE:-debian:bookworm-slim}" --tag "$image" "$repo/coolops"
hostkeys=$(docker volume create)
container=$(docker run --detach --network none \
    --mount "type=volume,src=$hostkeys,dst=/data/hostkeys" \
    --mount "type=bind,src=$fixture/site,dst=/data/sftp/cdp-test/site" \
    --mount "type=bind,src=$fixture/accounts.json,dst=/run/secrets/accounts,readonly" "$image")

wait_for_sshd() {
    local attempt
    for ((attempt = 0; attempt < 20; attempt++)); do
        if docker exec "$container" ssh-keyscan -T 1 -t ed25519 127.0.0.1 >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    docker logs "$container" >&2
    return 1
}

wait_for_sshd
account=$(docker exec "$container" getent passwd cdp-test)
password_hash=$(docker exec "$container" getent shadow cdp-test | cut -d: -f2)
host_key=$(docker exec "$container" ssh-keygen -lf /data/hostkeys/ssh_host_ed25519_key.pub)

docker restart "$container" >/dev/null
wait_for_sshd
[[ "$(docker inspect --format '{{.Id}}' "$container")" == "$container" ]]
[[ "$(docker exec "$container" getent passwd cdp-test)" == "$account" ]]
[[ "$(docker exec "$container" getent shadow cdp-test | cut -d: -f2)" == "$password_hash" ]]
[[ "$(docker exec "$container" ssh-keygen -lf /data/hostkeys/ssh_host_ed25519_key.pub)" == "$host_key" ]]
[[ "$(docker exec "$container" cat /data/sftp/cdp-test/site/object.txt)" == 'retained fixture' ]]
