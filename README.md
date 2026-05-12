# tyk-mcp-tykoas

Discover the tools/resources/prompts on an MCP server (Streamable HTTP transport)
and generate a Tyk OAS YAML with every primitive on the allow-list. Optionally
publishes the result straight to a Tyk Dashboard.

## Requirements

- `bash`, `curl`, `jq` (all preinstalled on macOS / standard Linux)
- For `--publish` only: one of `ruby` (default on macOS), `yq`, or
  `python3` with `pyyaml` — used to convert the YAML to JSON for the dashboard.

## Setup

Create a `.env` next to the script (or pass one with `--env-file`):

```
# Tyk Dashboard (for --publish)
TYK_DASHBOARD_URL=http://localhost:3000
TYK_DASHBOARD_TOKEN=<your dashboard user API key>

# Optional, depending on which MCP server you target
TYK_MCP_TOKEN=<bearer token if the MCP needs one>
ATLASSIAN_EMAIL=you@example.com
ATLASSIAN_TOKEN=<atlassian personal api token>
```

Add `.env` to `.gitignore`.

## Usage

```
./mcp-to-tykoas.sh <mcp-url> [options]
./mcp-to-tykoas.sh --help
```

| Option | Purpose |
|---|---|
| `--token <bearer>` | Bearer token for the MCP server (sets `Authorization: Bearer …`) |
| `--basic-auth <user:pass>` | Basic auth for the MCP server. The script base64-encodes it. |
| `--name <name>` | API name (default: derived from the URL path) |
| `--listen-path <path>` | Tyk listen path (default: `/<name>/`) |
| `--output <file>` | Output YAML file (default: `<name>-tykoas.yaml`) |
| `--publish` | POST the generated OAS to the dashboard at `<url>/api/mcps/` |
| `--dashboard-url <url>` | Dashboard base URL (env: `TYK_DASHBOARD_URL`) |
| `--dashboard-token <key>` | Dashboard API key (env: `TYK_DASHBOARD_TOKEN`) |
| `--env-file <path>` | Load `KEY=VALUE` pairs from a file |

**Precedence**: flag > existing env var > `.env` > prompt.

## Examples

The commands below were exercised against live MCP servers and produced a
valid Tyk OAS file. Add `--publish` to push directly to the dashboard.

### Local mock MCP (the one in `mcp-gateway` deployment)
```
./mcp-to-tykoas.sh http://localhost:8080/mock-mcp/mcp --name mock-mcp --publish
```

### Atlassian — Basic auth with a personal API token
Personal API token from <https://id.atlassian.com/manage-profile/security/api-tokens>.

```
set -a; source .env; set +a; ./mcp-to-tykoas.sh https://mcp.atlassian.com/v1/mcp --basic-auth "$ATLASSIAN_EMAIL:$ATLASSIAN_TOKEN" --name atlassian --publish
```

(The `set -a; source .env; set +a` exports the `.env` values into the current
shell so `$ATLASSIAN_EMAIL`/`$ATLASSIAN_TOKEN` expand on the command line.)

### DeepWiki — no auth, fastest sanity check
```
./mcp-to-tykoas.sh https://mcp.deepwiki.com/mcp --name deepwiki --publish
```

### Chainflip Broker — no auth
```
./mcp-to-tykoas.sh https://chainflip-broker.io/mcp --name chainflip --publish
```

### 402.bot — no auth, read-only
```
./mcp-to-tykoas.sh https://api.402.bot/mcp --name bot402 --publish
```

## Caveats

- **Tyk proxies HTTP MCP servers only.** stdio servers (e.g. the local
  `ghcr.io/github/github-mcp-server` Docker image) need a stdio→HTTP bridge
  in front before Tyk can sit in front of them.
- **GitHub's hosted MCP** (`https://api.githubcopilot.com/mcp/`) requires a
  Copilot entitlement on the account behind the PAT. A plain PAT returns
  `401 Token is not authorized`.
- **The generated OAS does not carry credentials to the upstream.** Clients
  hitting Tyk must send the MCP's own auth header themselves, or you need to
  configure upstream auth on the API in the dashboard after import.
- **Discovery uses your auth.** When `--basic-auth` / `--token` is set, the
  script presents that auth when *listing* primitives. If the server gates
  different tools behind different scopes, the OAS reflects what your token
  can see, not the full server surface.
