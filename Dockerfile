# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

ARG JAVA_IMAGE=amazoncorretto:21.0.13-alpine@sha256:600e99e39da14b6a909027a924136c423e9334cb7347a8a77d5908bdaa3011b7

FROM ${JAVA_IMAGE} AS base

RUN apk upgrade --no-cache zlib \
  && apk add --no-cache \
  curl \
  nano \
  bash

SHELL [ "bash", "-c" ]

COPY --from=ghcr.io/srs-hosting/rcon:v0.0.5@sha256:effa0b6f89db5f4edd7904677fb1671a88d48a4c62a92f331edbd5a850e34cee /rcon /usr/bin/rcon
COPY --chown=root:root rootfs/ /

RUN addgroup -g 1000 minecraft \
  && adduser -u 1000 -G minecraft -s /bin/sh -D minecraft

WORKDIR /minecraft

EXPOSE 25565

ENV ACCEPT_EULA=false
ENV EXTRA_JAVA_OPTS=""
ENV MEMORY_OPTS="-Xms128M -Xmx1G"

ENTRYPOINT [ "/entrypoint" ]

FROM scratch AS download-tools

COPY <<'__DOWNLOAD_EOF__' /download.sh
download() {
  # curl backs off on transient errors (including 429) and honors Retry-After.
  curl -fSsL --connect-timeout 10 --max-time 120 \
    --retry "${DOWNLOAD_RETRIES:-7}" --retry-max-time "${DOWNLOAD_RETRY_MAX_TIME:-180}" "$@"
}

verified_jar() {
  local url=$1 jar=$2 sha256
  download "${url}" -o "${jar}" || return
  sha256=$(download "${url}.sha256") || return
  printf '%s  %s\n' "${sha256}" "${jar}" | sha256sum -c
}

maven_jar() {
  local path=$1 jar=$2 origin
  shift 2
  if (( $# == 0 )); then
    set -- https://repo.maven.apache.org/maven2 https://maven-central.storage-download.googleapis.com/maven2
  fi

  for origin in "$@"; do
    if DOWNLOAD_RETRIES=2 DOWNLOAD_RETRY_MAX_TIME=20 verified_jar "${origin}/${path}" "${jar}"; then
      return 0
    fi
    rm -f -- "${jar}"
    printf 'Maven Central download or verification failed at %s for %s\n' "${origin}" "${path}" >&2
  done
  return 1
}

install_server() {
  local installer=$1 dir=$2 attempt delay status
  for ((attempt=1, delay=5; ; attempt++, delay*=2)); do
    if java -jar "${installer}" --installServer "${dir}"; then
      return 0
    else
      status=$?
    fi
    if (( attempt == 4 )); then
      return "${status}"
    fi
    # Reuse dependencies the installer already downloaded; stagger matrix retries.
    printf 'Installer failed (exit %s), retrying (attempt %s/4)\n' "${status}" "$((attempt + 1))" >&2
    sleep "$((delay + RANDOM % 5))"
  done
}
__DOWNLOAD_EOF__

FROM base AS rcon-fix

ARG ASM_VERSION=9.11.1

WORKDIR /rcon-fix

RUN --mount=type=bind,from=download-tools,source=/download.sh,target=/download.sh <<__DOCKER_EOF__
set -euxo pipefail
source /download.sh
for ARTIFACT in asm asm-tree; do
  maven_jar "org/ow2/asm/${ARTIFACT}/${ASM_VERSION}/${ARTIFACT}-${ASM_VERSION}.jar" "${ARTIFACT}.jar"
done
__DOCKER_EOF__

COPY rcon-fix/ /rcon-fix/src/
RUN javac --release 17 -g:none -cp asm.jar:asm-tree.jar -d classes $(find src -name '*.java')

FROM base AS paper

ARG PAPER_VERSION
ARG PAPER_BUILD

ENV PAPER_VERSION="${PAPER_VERSION}"
ENV PAPER_BUILD="${PAPER_BUILD}"

ENV MC_VARIANT=paper

RUN <<__DOCKER_EOF__
set -euxo pipefail
JAR="/paper-${PAPER_VERSION}-${PAPER_BUILD}.jar"
USER_AGENT="USA-RedDragon/docker-minecraft (https://github.com/USA-RedDragon/docker-minecraft)"

apk add --no-cache --virtual .paper-build jq

BUILD=$(curl -fSsL --retry 5 --retry-all-errors -A "${USER_AGENT}" "https://fill.papermc.io/v3/projects/paper/versions/${PAPER_VERSION}/builds/${PAPER_BUILD}")
URL=$(echo "${BUILD}" | jq -er '.downloads["server:default"].url')
SHA256=$(echo "${BUILD}" | jq -er '.downloads["server:default"].checksums.sha256')

curl -fSsL --retry 5 --retry-all-errors -A "${USER_AGENT}" "${URL}" -o "${JAR}"
echo "${SHA256}  ${JAR}" | sha256sum -c

apk del .paper-build
__DOCKER_EOF__

FROM base AS fabric

ARG MC_VERSION
ARG FABRIC_VERSION
ARG INSTALLER_VERSION

ENV MC_VERSION=${MC_VERSION}
ENV FABRIC_VERSION=${FABRIC_VERSION}
ENV INSTALLER_VERSION=${INSTALLER_VERSION}

ENV MC_VARIANT=fabric

RUN <<__DOCKER_EOF__
set -euxo pipefail
JAR="/fabric-${MC_VERSION}-${FABRIC_VERSION}-${INSTALLER_VERSION}.jar"

curl -fSsL --retry 5 --retry-all-errors "https://meta.fabricmc.net/v2/versions/loader/${MC_VERSION}/${FABRIC_VERSION}/${INSTALLER_VERSION}/server/jar" -o "${JAR}"
__DOCKER_EOF__

FROM base AS forge-install

ARG FORGE_VERSION

RUN --mount=type=bind,from=download-tools,source=/download.sh,target=/download.sh <<__DOCKER_EOF__
set -euxo pipefail
source /download.sh
INSTALLER="forge-${FORGE_VERSION}-installer.jar"
BASE_URL="https://maven.minecraftforge.net/net/minecraftforge/forge/${FORGE_VERSION}"

verified_jar "${BASE_URL}/${INSTALLER}" "${INSTALLER}"
install_server "${INSTALLER}" /forge
rm -f "${INSTALLER}" "${INSTALLER}.log" /forge/run.bat
rm -rf /tmp/*
__DOCKER_EOF__

FROM base AS forge

ARG FORGE_VERSION
ARG FORGE_NETTY_VERSION
ENV FORGE_VERSION=${FORGE_VERSION}

ENV MC_VARIANT=forge

RUN --mount=type=bind,from=forge-install,source=/forge,target=/installed \
    --mount=type=bind,from=rcon-fix,source=/rcon-fix,target=/rcon-fix \
    --mount=type=bind,from=download-tools,source=/download.sh,target=/download.sh <<__DOCKER_EOF__
set -euxo pipefail
source /download.sh
cp -a /installed /forge

# The generated argument file references libraries relative to the install
# directory. Make them absolute so the server can run from /minecraft.
ARGS_FILE="/forge/libraries/net/minecraftforge/forge/${FORGE_VERSION}/unix_args.txt"
sed -i \
  -e 's#libraries/#/forge/libraries/#g' \
  -e 's#^-DlibraryDirectory=libraries$#-DlibraryDirectory=/forge/libraries#' \
  "${ARGS_FILE}"

# Keep Minecraft's Netty modules and native classifiers on the same patched release.
if [ -n "${FORGE_NETTY_VERSION:-}" ]; then
  NETTY_DIR=/forge/libraries/io/netty
  NETTY_OLD=4.1.82.Final
  test -f "${NETTY_DIR}/netty-handler/${NETTY_OLD}/netty-handler-${NETTY_OLD}.jar"
  shopt -s nullglob
  for JAR in "${NETTY_DIR}"/netty-*/"${NETTY_OLD}"/*.jar; do
    MODULE_DIR=${JAR%/*/*}
    MODULE=${MODULE_DIR##*/}
    OLD_NAME=${JAR##*/}
    NAME="${MODULE}-${FORGE_NETTY_VERSION}${OLD_NAME#"${MODULE}-${NETTY_OLD}"}"
    DIR="${MODULE_DIR}/${FORGE_NETTY_VERSION}"
    mkdir -p "${DIR}"
    maven_jar "io/netty/${MODULE}/${FORGE_NETTY_VERSION}/${NAME}" "${DIR}/${NAME}"
    sed -i "s#${JAR}#${DIR}/${NAME}#g" "${ARGS_FILE}"
    rm -f "${JAR}"
  done
fi

SHIM="/forge/forge-${FORGE_VERSION}-shim.jar"
if [ -f "${SHIM}" ]; then
  MAIN=$(unzip -p "${SHIM}" bootstrap-shim.properties | tr -d '\r' | sed -n 's/^Main-Class=//p')
  LAUNCH=$(unzip -p "${SHIM}" bootstrap-shim.properties | tr -d '\r' | sed -n 's/^Arguments=//p')
  CLASSPATH=$(unzip -p "${SHIM}" bootstrap-shim.list | tr -d '\r' | cut -f3 | sed 's#^#/forge/libraries/#' | paste -sd: -)
  sed -i "s# -jar forge-${FORGE_VERSION}-shim.jar# -cp ${CLASSPATH} ${MAIN} ${LAUNCH}#" "${ARGS_FILE}"
fi

MC_VERSION="${FORGE_VERSION%%-*}"
SERVER_LIBS="/forge/libraries/net/minecraft/server"
shopt -s nullglob
rm -rf \
  "${SERVER_LIBS}/${MC_VERSION}/server-${MC_VERSION}.jar" \
  "${SERVER_LIBS}"/*/server-*-{bundled,unpacked,slim}.jar \
  "${SERVER_LIBS}"/*/server-*-mappings.*

java -cp /rcon-fix/classes:/rcon-fix/asm.jar:/rcon-fix/asm-tree.jar rconfix.RconFix $(find /forge -name '*.jar')
__DOCKER_EOF__

FROM base AS neoforge-install

ARG NEOFORGE_VERSION

RUN --mount=type=bind,from=download-tools,source=/download.sh,target=/download.sh <<__DOCKER_EOF__
set -euxo pipefail
source /download.sh
INSTALLER="neoforge-${NEOFORGE_VERSION}-installer.jar"
BASE_URL="https://maven.neoforged.net/releases/net/neoforged/neoforge/${NEOFORGE_VERSION}"

verified_jar "${BASE_URL}/${INSTALLER}" "${INSTALLER}"
install_server "${INSTALLER}" /neoforge
rm -f "${INSTALLER}" "${INSTALLER}.log" /neoforge/run.bat
rm -rf /tmp/*
__DOCKER_EOF__

FROM base AS neoforge

ARG NEOFORGE_VERSION
ENV NEOFORGE_VERSION=${NEOFORGE_VERSION}

ENV MC_VARIANT=neoforge

RUN --mount=type=bind,from=neoforge-install,source=/neoforge,target=/installed \
    --mount=type=bind,from=rcon-fix,source=/rcon-fix,target=/rcon-fix <<__DOCKER_EOF__
set -euxo pipefail
cp -a /installed /neoforge

ARGS_FILE="/neoforge/libraries/net/neoforged/neoforge/${NEOFORGE_VERSION}/unix_args.txt"
sed -i \
  -e 's#libraries/#/neoforge/libraries/#g' \
  -e 's#-DlibraryDirectory=libraries#-DlibraryDirectory=/neoforge/libraries#' \
  "${ARGS_FILE}"

SERVER_LIBS="/neoforge/libraries/net/minecraft/server"
shopt -s nullglob extglob
rm -rf \
  "${SERVER_LIBS}"/*/server-+([0-9.]).jar \
  "${SERVER_LIBS}"/*/server-*-{bundled,unpacked,slim}.jar \
  "${SERVER_LIBS}"/*/server-*-mappings.*

java -cp /rcon-fix/classes:/rcon-fix/asm.jar:/rcon-fix/asm-tree.jar rconfix.RconFix $(find /neoforge -name '*.jar')
__DOCKER_EOF__
