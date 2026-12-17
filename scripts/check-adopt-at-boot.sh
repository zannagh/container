#! /bin/bash
# Copyright © 2026 Apple Inc. and the container project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Checks on a running system that a restart of the API server takes over a running container
# instead of reporting it as stopped, and that `start` cannot stop a VM the API server has
# not taken over. Restarts only the API server; other containers keep running.
#
# Usage: check-adopt-at-boot.sh [container-binary]
#   CHECK_REFUSAL=1  also restart the API server once with CONTAINER_ADOPT_AT_BOOT=0 to check that
#                    `start` refuses, then restart it again with its own launchd plist.

set -euo pipefail

CONTAINER="${1:-container}"
NAME="adopt-at-boot-check"
IMAGE="docker.io/library/alpine:3.20"
DOMAIN="gui/$(id -u)"
if [ "$(launchctl managername)" = "Background" ]; then
    DOMAIN="user/$(id -u)"
fi
APISERVER="${DOMAIN}/com.apple.container.apiserver"
HELPER="${DOMAIN}/com.apple.container.container-runtime-linux.${NAME}"
APP_ROOT="${HOME}/Library/Application Support/com.apple.container"
PLIST="${APP_ROOT}/apiserver/apiserver.plist"

fail() { echo "FAIL: $*" >&2; exit 1; }
step() { echo "== $*"; }

helper_pid() { { launchctl print "${HELPER}" 2>/dev/null || true; } | awk -F' = ' '/^\tpid = /{print $2}'; }
state_of() { "${CONTAINER}" ls -a --format json | /usr/bin/python3 -c "import json,sys; print(next((c['status'] for c in json.load(sys.stdin) if c['configuration']['id']=='${NAME}'), 'missing'))"; }

wait_for_apiserver() {
    for _ in $(seq 1 60); do
        if "${CONTAINER}" ls >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    fail "API server did not come back"
}

# bootout returns before launchd has torn the job down; retry until bootstrap takes.
bootstrap_apiserver() {
    for _ in $(seq 1 20); do
        if launchctl bootstrap "${DOMAIN}" "$1" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    fail "could not bootstrap the API server from $1"
}

TMP_PLIST=""
TMP_DIR=""
cleanup() {
    if [ -n "${TMP_PLIST}" ]; then
        echo "restoring the API server from ${PLIST}" >&2
        launchctl bootout "${APISERVER}" 2>/dev/null || true
        bootstrap_apiserver "${PLIST}" || true
        rm -f "${TMP_PLIST}"
        rmdir "${TMP_DIR}" 2>/dev/null || true
    fi
    "${CONTAINER}" stop "${NAME}" >/dev/null 2>&1 || true
    "${CONTAINER}" rm "${NAME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

restart_apiserver() {
    launchctl kickstart -k "${APISERVER}"
    wait_for_apiserver
}

step "start ${NAME}"
"${CONTAINER}" run -d --name "${NAME}" "${IMAGE}" sleep 3600 >/dev/null
PID_BEFORE="$(helper_pid)"
[ -n "${PID_BEFORE}" ] || fail "no runtime helper pid for ${NAME}"
echo "runtime helper pid ${PID_BEFORE}, state $(state_of)"

step "restart only the API server"
restart_apiserver
STATE="$(state_of)"
echo "state after restart: ${STATE}, helper pid $(helper_pid)"
[ "${STATE}" = "running" ] || fail "expected running after API server restart, got ${STATE}"
[ "$(helper_pid)" = "${PID_BEFORE}" ] || fail "runtime helper was replaced"

step "exec into the adopted container"
OUT="$("${CONTAINER}" exec "${NAME}" echo adopted-ok)"
[ "${OUT}" = "adopted-ok" ] || fail "exec returned '${OUT}'"
echo "${OUT}"

# The CLI returns early for a running container, so this checks the reported state end to end.
step "start on the adopted container leaves it alone"
"${CONTAINER}" start "${NAME}"
[ "$(helper_pid)" = "${PID_BEFORE}" ] || fail "start replaced the runtime helper"
[ "$(state_of)" = "running" ] || fail "start changed the state"

if [ "${CHECK_REFUSAL:-0}" = "1" ]; then
    step "restart the API server with adoption turned off"
    TMP_DIR="$(mktemp -d -t apiserver-noadopt)"
    TMP_PLIST="${TMP_DIR}/apiserver.plist"
    cp "${PLIST}" "${TMP_PLIST}"
    /usr/libexec/PlistBuddy -c "Add :EnvironmentVariables:CONTAINER_ADOPT_AT_BOOT string 0" "${TMP_PLIST}"
    launchctl bootout "${APISERVER}" || true
    bootstrap_apiserver "${TMP_PLIST}"
    wait_for_apiserver
    STATE="$(state_of)"
    echo "state without adoption: ${STATE}"
    [ "${STATE}" = "stopped" ] || fail "expected stopped without adoption, got ${STATE}"

    step "start must refuse while the helper runs"
    if "${CONTAINER}" start "${NAME}"; then
        fail "start did not refuse"
    fi
    [ "$(helper_pid)" = "${PID_BEFORE}" ] || fail "refused start still replaced or stopped the runtime helper"
    echo "refused; helper pid still ${PID_BEFORE}"

    step "rm without --force must refuse while the helper runs"
    if "${CONTAINER}" rm "${NAME}"; then
        fail "rm did not refuse"
    fi
    [ "$(helper_pid)" = "${PID_BEFORE}" ] || fail "refused rm still stopped the runtime helper"
    echo "refused; helper pid still ${PID_BEFORE}"

    step "restart the API server with its own plist, adoption on"
    launchctl bootout "${APISERVER}" || true
    bootstrap_apiserver "${PLIST}"
    wait_for_apiserver
    rm -f "${TMP_PLIST}"
    rmdir "${TMP_DIR}"
    TMP_PLIST=""
    [ "$(state_of)" = "running" ] || fail "not adopted after restoring the API server"
    echo "adopted again"
fi

step "stop and remove ${NAME}"
"${CONTAINER}" stop "${NAME}" >/dev/null
"${CONTAINER}" rm "${NAME}" >/dev/null
echo "PASS"
