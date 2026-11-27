#!/usr/bin/env bash
set -euo pipefail

base_url=${GATEWAY_URL:-http://127.0.0.1:8088/v1}
key=$(<secrets/keys/default.key)
prompt='{"model":"qwen-27b","max_tokens":4,"messages":[{"role":"user","content":"Gateway smoke test: say OK."}]}'
response=$(mktemp)
trap 'rm -f "$response"' EXIT

assert_status() {
    local expected=$1 label=$2 actual
    shift 2
    actual=$(curl --silent --show-error --max-time 90 -o "$response" -w '%{http_code}' "$@")
    if [[ $actual != "$expected" ]]; then
        printf '%s: ожидался HTTP %s, получен %s\n' "$label" "$expected" "$actual" >&2
        exit 1
    fi
    printf '%s: HTTP %s\n' "$label" "$actual"
}

assert_authenticated() {
    assert_status "$1" "$2" -H @- "${@:3}" < <(printf 'Authorization: Bearer %s\n' "$key")
}

# Compose publishes the port just before agentgateway starts listening.
curl --silent --retry 5 --retry-all-errors --retry-delay 1 --max-time 5 \
    -o /dev/null "$base_url/models" || true

assert_status 401 'Без ключа (chat)' --json "$prompt" "$base_url/chat/completions"
assert_status 401 'Неверный ключ (models)' -H 'Authorization: Bearer invalid-gateway-key' "$base_url/models"
assert_authenticated 200 'Список моделей' "$base_url/models"
jq -e '[.data[].id] == ["qwen-27b"]' "$response" >/dev/null

assert_authenticated 404 'Неизвестная модель' --json "${prompt/qwen-27b/unknown-model}" \
    "$base_url/chat/completions"
assert_authenticated 200 'Обычный ответ' --json "$prompt" "$base_url/chat/completions"
jq -e '.model == "qwen-27b" and (.choices | length > 0) and .usage.total_tokens > 0' "$response" >/dev/null

stream_prompt=$(jq -c '. + {stream: true, stream_options: {include_usage: true}}' <<< "$prompt")
assert_authenticated 200 'Потоковый ответ' -N --json "$stream_prompt" "$base_url/chat/completions"
grep -Fxq 'data: [DONE]' "$response"
sed -n 's/^data: \({.*}\)$/\1/p' "$response" |
    jq -es 'any(.[]; .choices[0].delta != null) and any(.[]; .usage.total_tokens > 0)' >/dev/null
printf 'SSE: получены чанки, usage и [DONE]\n'
