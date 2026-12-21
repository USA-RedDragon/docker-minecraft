#!/usr/bin/env bash
# Boot the built image with the private production JARs, but not its world or settings.
set -euo pipefail

image=$1
mods=$(realpath "$2")
name="modpack-smoke-${BASHPID}"
shopt -s nullglob
jars=("${mods}"/*.jar)
if (( ${#jars[@]} == 0 )); then
  echo '::error::No modpack JARs to test'
  exit 1
fi

logs=$(mktemp)
cleanup() {
  docker rm -fv "${name}" > /dev/null 2>&1 || true
  rm -f "${logs}"
}
trap cleanup EXIT

# Do not match normal Mixin startup messages or optional compatibility warnings.
fatal='InjectionError|InvalidMixinException|MixinApplyError|MixinTransformerError|Mixin apply failed|Mixin.*FAILED during|Encountered an unexpected exception|Failed to start the minecraft server|Crash report saved|A fatal error has been detected'
ready='Done \([0-9.]+s\)! For help, type "help"'

fail() {
  echo "::error::${image}: $1"
  # Show the relevant error without dumping the mod list or any crash files.
  grep -iE -m 8 -- "${fatal}" "${logs}" || true
  exit 1
}

# No ports, host credentials or outbound network. The container's writable
# layer holds only scratch settings, config generated at boot, and a new world.
docker run -d --name "${name}" --network none --security-opt no-new-privileges \
  --mount "type=bind,src=${mods},dst=/minecraft/mods,readonly" \
  -e ACCEPT_EULA=true -e RCON_PASSWORD=smoke-test -e 'MEMORY_OPTS=-Xms512M -Xmx3G' \
  "${image}" > /dev/null

while (( SECONDS < 300 )); do
  docker logs "${name}" > "${logs}" 2>&1
  if grep -iqE -- "${fatal}" "${logs}"; then
    fail 'modpack startup hit a Mixin error or crashed'
  fi
  if [ "$(docker inspect -f '{{.State.Running}}' "${name}")" != true ]; then
    docker logs "${name}" > "${logs}" 2>&1
    fail 'server exited before becoming ready with the modpack'
  fi
  if grep -Eq -- "${ready}" "${logs}" && docker exec "${name}" /health; then
    echo "${image}: modpack smoke test passed (${#jars[@]} JARs; server ready and healthy)"
    exit 0
  fi
  sleep 2
done
fail 'server did not become ready with the modpack within 300s'
