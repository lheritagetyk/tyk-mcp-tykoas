#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 <mcp-url> [options]

Connects to an MCP server (Streamable HTTP transport), discovers all
tools/resources/prompts, and writes a Tyk OAS YAML with every primitive
on the allow-list. Optionally publishes the result to a Tyk Dashboard.

Options:
  --token <bearer>         Bearer token for the MCP server (optional)
  --basic-auth <user:pw>   Basic auth for the MCP server, e.g. for Atlassian
                           use "email@x.com:atlassian_api_token". The script
                           base64-encodes it. Mutually exclusive with --token.
  --name <name>            API name (default: derived from URL)
  --listen-path <path>     Tyk listen path, e.g. /my-mcp/ (default: /<name>/)
  --output <file>          Output YAML file (default: <name>-tykoas.yaml)

  --publish                POST the generated definition to a Tyk Dashboard
  --dashboard-url <url>    Dashboard base URL (env: TYK_DASHBOARD_URL)
  --dashboard-token <key>  Dashboard API key  (env: TYK_DASHBOARD_TOKEN)
                           Missing values are prompted for when --publish.

  --env-file <path>        Load KEY=VALUE pairs from a file. Lookup order:
                           --env-file path, ./.env, <script-dir>/.env.
                           Existing environment variables are not overridden.

  -h, --help               Show this help

Recognised env vars (script + .env file):
  TYK_DASHBOARD_URL, TYK_DASHBOARD_TOKEN, TYK_MCP_TOKEN

Examples:
  $0 http://localhost:7878/mcp
  $0 https://mcp.example.com/mcp --token sk-abc123 --name corp-mcp
  $0 http://localhost:7878/mcp --publish        # reads ./.env
  $0 http://localhost:7878/mcp --publish --env-file ~/.tyk-demo.env
EOF
}

load_env_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  echo "==> loading env from $f" >&2
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    line="${line#export }"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    val=$(printf '%s' "$val" | sed -E 's/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/')
    if [[ -z "${!key:-}" ]]; then
      export "$key=$val"
    fi
  done < "$f"
}

MCP_URL=""
TOKEN=""
BASIC_AUTH=""
API_NAME=""
LISTEN_PATH=""
OUTPUT=""
PUBLISH=0
ENV_FILE=""
DASH_URL="${TYK_DASHBOARD_URL:-}"
DASH_TOKEN="${TYK_DASHBOARD_TOKEN:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --token)            TOKEN="$2"; shift 2 ;;
    --basic-auth)       BASIC_AUTH="$2"; shift 2 ;;
    --name)             API_NAME="$2"; shift 2 ;;
    --listen-path)      LISTEN_PATH="$2"; shift 2 ;;
    --output)           OUTPUT="$2"; shift 2 ;;
    --publish)          PUBLISH=1; shift ;;
    --dashboard-url)    DASH_URL="$2"; shift 2 ;;
    --dashboard-token)  DASH_TOKEN="$2"; shift 2 ;;
    --env-file)         ENV_FILE="$2"; shift 2 ;;
    -h|--help)          usage; exit 0 ;;
    -*)                 echo "Unknown flag: $1" >&2; usage; exit 1 ;;
    *)
      if [[ -z "$MCP_URL" ]]; then MCP_URL="$1"; shift
      else echo "Unexpected argument: $1" >&2; usage; exit 1; fi
      ;;
  esac
done

EFFECTIVE_ENV_FILE=""
if [[ -n "$ENV_FILE" ]]; then
  [[ -f "$ENV_FILE" ]] || { echo "env file not found: $ENV_FILE" >&2; exit 1; }
  EFFECTIVE_ENV_FILE="$ENV_FILE"
elif [[ -f .env ]]; then
  EFFECTIVE_ENV_FILE=.env
elif [[ -f "$(dirname "$0")/.env" ]]; then
  EFFECTIVE_ENV_FILE="$(dirname "$0")/.env"
fi
if [[ -n "$EFFECTIVE_ENV_FILE" ]]; then
  load_env_file "$EFFECTIVE_ENV_FILE"
  [[ -z "$TOKEN" && -z "$BASIC_AUTH" ]] && TOKEN="${TYK_MCP_TOKEN:-}"
  [[ -z "$DASH_URL"   ]] && DASH_URL="${TYK_DASHBOARD_URL:-}"
  [[ -z "$DASH_TOKEN" ]] && DASH_TOKEN="${TYK_DASHBOARD_TOKEN:-}"
fi

[[ -z "$MCP_URL" ]] && { usage; exit 1; }
command -v jq   >/dev/null || { echo "jq is required (brew install jq)"   >&2; exit 1; }
command -v curl >/dev/null || { echo "curl is required" >&2; exit 1; }

if [[ -z "$API_NAME" ]]; then
  path_part=$(printf '%s' "$MCP_URL" | sed -E 's|^https?://[^/]+||')
  if [[ -n "$path_part" && "$path_part" != "/" ]]; then
    API_NAME=$(printf '%s' "$path_part" | sed -E 's|^/+||; s|/+$||' | tr '/' '-')
  else
    API_NAME=$(printf '%s' "$MCP_URL" | sed -E 's|^https?://||; s|/.*||; s|:.*||' | tr '.' '-')
  fi
fi
[[ -z "$LISTEN_PATH" ]] && LISTEN_PATH="/${API_NAME}/"
[[ "${LISTEN_PATH: -1}" != "/" ]] && LISTEN_PATH="${LISTEN_PATH}/"
SERVER_URL="${LISTEN_PATH%/}"
[[ -z "$OUTPUT" ]] && OUTPUT="${API_NAME}-tykoas.yaml"

[[ -n "$TOKEN" && -n "$BASIC_AUTH" ]] && { echo "use --token OR --basic-auth, not both" >&2; exit 1; }

CURL_HEADERS=(-H "Content-Type: application/json" -H "Accept: application/json, text/event-stream")
if [[ -n "$BASIC_AUTH" ]]; then
  BASIC_AUTH_B64=$(printf '%s' "$BASIC_AUTH" | base64 | tr -d '\n')
  CURL_HEADERS+=(-H "Authorization: Basic $BASIC_AUTH_B64")
elif [[ -n "$TOKEN" ]]; then
  CURL_HEADERS+=(-H "Authorization: Bearer $TOKEN")
fi

HDRS_FILE=$(mktemp); trap 'rm -f "$HDRS_FILE"' EXIT

# Parse JSON or SSE response (returns the first JSON payload).
parse_payload() {
  local raw="$1"
  if printf '%s' "$raw" | grep -q '^data:'; then
    printf '%s' "$raw" | awk '/^data:/{sub(/^data:[ \t]*/,""); print; exit}'
  else
    printf '%s' "$raw"
  fi
}

echo "==> initializing $MCP_URL" >&2
INIT_BODY=$(jq -nc '{
  jsonrpc:"2.0", id:1, method:"initialize",
  params:{
    protocolVersion:"2025-06-18",
    capabilities:{},
    clientInfo:{name:"tyk-mcp-tykoas", version:"0.1.0"}
  }
}')

INIT_RAW=$(curl -sS --max-time 30 -D "$HDRS_FILE" "${CURL_HEADERS[@]}" --data "$INIT_BODY" "$MCP_URL") \
  || { echo "initialize failed against $MCP_URL" >&2; exit 1; }

SESSION_ID=$(awk 'tolower($0) ~ /^mcp-session-id:/{sub(/^[^:]+:[ \t]*/,""); gsub(/\r/,""); print; exit}' "$HDRS_FILE" || true)
SESSION_HDR=()
[[ -n "$SESSION_ID" ]] && SESSION_HDR=(-H "Mcp-Session-Id: $SESSION_ID")

INIT_JSON=$(parse_payload "$INIT_RAW")
if printf '%s' "$INIT_JSON" | jq -e '.error' >/dev/null 2>&1; then
  echo "initialize error: $(printf '%s' "$INIT_JSON" | jq -r '.error.message')" >&2
  exit 1
fi

# initialized notification (best-effort, no response expected).
curl -sS --max-time 10 "${CURL_HEADERS[@]}" ${SESSION_HDR[@]+"${SESSION_HDR[@]}"} \
  --data '{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}' \
  "$MCP_URL" >/dev/null 2>&1 || true

fetch_list() {
  local method="$1" id="$2"
  local body raw
  body=$(jq -nc --arg m "$method" --argjson i "$id" '{jsonrpc:"2.0",id:$i,method:$m,params:{}}')
  raw=$(curl -sS --max-time 30 "${CURL_HEADERS[@]}" ${SESSION_HDR[@]+"${SESSION_HDR[@]}"} --data "$body" "$MCP_URL" 2>/dev/null || true)
  parse_payload "$raw"
}

echo "==> listing primitives" >&2
TOOLS_JSON=$(fetch_list "tools/list" 2)
RES_JSON=$(fetch_list "resources/list" 3)
PROMPTS_JSON=$(fetch_list "prompts/list" 4)

extract_names() {
  local json="$1" path="$2"
  printf '%s' "$json" | jq -r "$path"' // empty' 2>/dev/null || true
}

TOOLS=$(extract_names   "$TOOLS_JSON"   '.result.tools[]?.name')
RES=$(extract_names     "$RES_JSON"     '.result.resources[]?.name')
PROMPTS=$(extract_names "$PROMPTS_JSON" '.result.prompts[]?.name')

count() { [[ -z "$1" ]] && echo 0 || printf '%s\n' "$1" | grep -c .; }
N_TOOLS=$(count "$TOOLS"); N_RES=$(count "$RES"); N_PROMPTS=$(count "$PROMPTS")

yaml_key() {
  # Quote keys that aren't a plain identifier, to keep the YAML safe.
  local n="$1"
  if [[ "$n" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
    printf '%s' "$n"
  else
    printf '"%s"' "${n//\"/\\\"}"
  fi
}

emit_block() {
  local heading="$1" names="$2"
  [[ -z "$names" ]] && return 0
  printf '    %s:\n' "$heading"
  while IFS= read -r n; do
    [[ -z "$n" ]] && continue
    printf '      %s:\n        allow:\n          enabled: true\n' "$(yaml_key "$n")"
  done <<< "$names"
}

{
  cat <<EOF
info:
  title: ${API_NAME}
  version: 1.0.0
openapi: 3.0.3
servers:
  - url: ${SERVER_URL}
security: []
paths: {}
components:
  securitySchemes: {}
x-tyk-api-gateway:
  info:
    name: ${API_NAME}
    state:
      active: true
      internal: false
  middleware:
EOF
  emit_block mcpPrompts   "$PROMPTS"
  emit_block mcpResources "$RES"
  emit_block mcpTools     "$TOOLS"
  if [[ "$N_TOOLS$N_RES$N_PROMPTS" == "000" ]]; then
    printf '    {}\n'
  fi
  cat <<EOF
  server:
    detailedTracing:
      enabled: true
    listenPath:
      strip: true
      value: ${LISTEN_PATH}
  upstream:
    proxy:
      enabled: false
      url: ''
    url: ${MCP_URL}
EOF
} > "$OUTPUT"

echo "==> wrote $OUTPUT" >&2
echo "    tools: $N_TOOLS   resources: $N_RES   prompts: $N_PROMPTS" >&2

if [[ $PUBLISH -eq 1 ]]; then
  if [[ -z "$DASH_URL" ]]; then
    printf 'Tyk dashboard URL: ' >&2
    read -r DASH_URL
  fi
  if [[ -z "$DASH_TOKEN" ]]; then
    printf 'Tyk dashboard API key: ' >&2
    read -r DASH_TOKEN
  fi
  [[ -z "$DASH_URL" || -z "$DASH_TOKEN" ]] && { echo "dashboard url + token are required for --publish" >&2; exit 1; }
  DASH_URL="${DASH_URL%/}"

  yaml_to_json() {
    if command -v yq >/dev/null 2>&1; then
      yq -o=json e '.' -
    elif command -v ruby >/dev/null 2>&1; then
      ruby -ryaml -rjson -e 'puts JSON.dump(YAML.load(STDIN.read))'
    elif command -v python3 >/dev/null 2>&1; then
      python3 -c 'import sys,json; import yaml; print(json.dumps(yaml.safe_load(sys.stdin.read())))'
    else
      return 1
    fi
  }

  JSON_BODY=$(yaml_to_json < "$OUTPUT") || { echo "need yq, ruby, or python3+pyyaml to convert YAML to JSON" >&2; exit 1; }

  echo "==> publishing to $DASH_URL/api/mcps/" >&2
  RESP=$(curl -sS -w '\n__HTTP_STATUS__:%{http_code}' \
    -X POST "$DASH_URL/api/mcps/" \
    -H "Authorization: $DASH_TOKEN" \
    -H "Content-Type: application/json" \
    --data "$JSON_BODY")

  STATUS=$(printf '%s' "$RESP" | awk -F: '/^__HTTP_STATUS__:/{print $2; exit}')
  BODY=$(printf '%s' "$RESP" | sed '/^__HTTP_STATUS__:/d')

  if [[ "$STATUS" =~ ^2 ]]; then
    META=$(printf '%s' "$BODY" | jq -r '.Meta // .meta // .id // empty' 2>/dev/null || true)
    MSG=$(printf '%s' "$BODY" | jq -r '.Message // .message // empty' 2>/dev/null || true)
    echo "==> published (HTTP $STATUS)" >&2
    [[ -n "$MSG"  ]] && echo "    message: $MSG"  >&2
    [[ -n "$META" ]] && echo "    api id:  $META" >&2
  else
    echo "==> publish failed (HTTP $STATUS)" >&2
    echo "$BODY" >&2
    exit 1
  fi
fi
