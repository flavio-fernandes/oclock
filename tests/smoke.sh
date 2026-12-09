#!/usr/bin/env bash

set -euo pipefail

binary=${1:-./oclock-sandbox}
port=${OCLOCK_TEST_PORT:-18080}
test_dir=$(mktemp -d)
pid=

cleanup() {
    if [[ -n ${pid} ]] && kill -0 "${pid}" 2>/dev/null; then
        kill "${pid}" 2>/dev/null || true
        wait "${pid}" 2>/dev/null || true
    fi
    rm -rf "${test_dir}"
}
trap cleanup EXIT

# Version must work outside the checkout, without starting the application.
expected_version=unknown
if [[ -z $(git rev-parse --show-prefix 2>/dev/null) ]] &&
   commit=$(git rev-parse --verify HEAD 2>/dev/null); then
    expected_version=${commit}
    if ! git diff --quiet HEAD --; then expected_version+=-dirty; fi
fi
absolute_binary=$(realpath "${binary}")
(cd "${test_dir}" && timeout 5 "${absolute_binary}" --version) >"${test_dir}/version.txt"
printf 'oclock %s\n' "${expected_version}" | cmp - "${test_dir}/version.txt"

if "${binary}" -p 0 -l "${test_dir}/invalid-port.log" >/dev/null 2>&1; then
    echo "invalid port was accepted" >&2
    exit 1
fi
set +e
timeout 10 "${binary}" -b not-an-ip -p "${port}" \
    -l "${test_dir}/invalid-address.log" >/dev/null 2>&1
invalid_address_status=$?
set -e
if ((invalid_address_status == 0)); then
    echo "invalid bind address was accepted" >&2
    exit 1
fi
if ((invalid_address_status == 124)); then
    echo "invalid bind address made shutdown hang" >&2
    exit 1
fi

"${binary}" \
    -b 127.0.0.1 \
    -p "${port}" \
    -l "${test_dir}/pulsar.log" \
    -M 127.0.0.1 \
    >"${test_dir}/stdout.log" 2>"${test_dir}/stderr.log" &
pid=$!

base_url="http://127.0.0.1:${port}"
for _ in $(seq 1 100); do
    if curl --fail --silent "${base_url}/status" >"${test_dir}/status.txt"; then
        break
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
        echo "oclock exited before becoming ready" >&2
        cat "${test_dir}/stderr.log" >&2
        exit 1
    fi
    sleep 0.05
done

grep -q "Stats and status" "${test_dir}/status.txt"
# The system block and the dim flag are additions to the legacy page; the lines
# above them are asserted by tests/status_tests.cpp against an exact buffer.
grep -q '^display_dimmed: \(yes\|no\)$' "${test_dir}/status.txt"
grep -q '^cpu_load: ' "${test_dir}/status.txt"
grep -q '^mem_free_kb: [0-9]\+$' "${test_dir}/status.txt"
[[ -f "${test_dir}/pulsar.log" ]]
curl --fail --silent --show-error "${base_url}/" >"${test_dir}/root.html"
grep -q "href='stop'" "${test_dir}/root.html"
grep -q "href='status.json'" "${test_dir}/root.html"

# The JSON representation, served as JSON rather than as text.
curl --fail --silent --show-error --dump-header "${test_dir}/status-json.headers" \
    "${base_url}/status.json" >"${test_dir}/status.json"
grep -qi '^Content-Type: application/json' "${test_dir}/status-json.headers"
grep -q '"version": 1' "${test_dir}/status.json"
grep -q '"cpu_load"' "${test_dir}/status.json"
grep -q '"mem_free_kb"' "${test_dir}/status.json"
grep -q '"dimmed": \(true\|false\)' "${test_dir}/status.json"

request_pids=()
for _ in $(seq 1 32); do
    curl --fail --silent "${base_url}/status" >/dev/null &
    request_pids+=("$!")
done
for request_pid in "${request_pids[@]}"; do
    wait "${request_pid}"
done

printf -v long_message '%300s' ''
long_message=${long_message// /A}
long_message_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --request POST "${base_url}/msgMode" \
    --data-urlencode "msg=${long_message}")
[[ ${long_message_status} == 204 ]]

invalid_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --request POST "${base_url}/dictionary" \
    --data 'dictionaryOperation=add&dictionaryKey=bad&dictionaryData=x&dictionaryTimeout=not-a-number')
[[ ${invalid_status} == 500 ]]

legacy_timeout_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --request POST "${base_url}/dictionary" \
    --data 'dictionaryOperation=add&dictionaryKey=legacy-timeout&dictionaryData=accepted&dictionaryTimeout=60000ms')
[[ ${legacy_timeout_status} == 204 ]]

empty_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --request POST "${base_url}/dictionary" \
    --data 'dictionaryOperation=add&dictionaryKey=empty-value&dictionaryData=&dictionaryTimeout=-1')
[[ ${empty_status} == 204 ]]
curl --fail --silent --show-error "${base_url}/status" |
    grep -q 'dict: empty-value =>'

# Dictionary values arrive from POSTs and land verbatim in the JSON document.
# Anything that would break out of a JSON string has to come back escaped.
hostile_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    --request POST "${base_url}/dictionary" \
    --data-urlencode 'dictionaryOperation=add' \
    --data-urlencode 'dictionaryKey=hostile' \
    --data-urlencode 'dictionaryData=quote" backslash\ brace}' \
    --data-urlencode 'dictionaryTimeout=-1')
[[ ${hostile_status} == 204 ]]
curl --fail --silent --show-error "${base_url}/status.json" >"${test_dir}/hostile.json"
grep -Fq '"hostile": "quote\" backslash\\ brace}"' "${test_dir}/hostile.json"

get_stop_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
    "${base_url}/stop")
[[ ${get_stop_status} == 204 ]]

wait "${pid}"
pid=
echo "smoke test passed"
