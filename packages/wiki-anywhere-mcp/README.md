# wiki-anywhere-mcp

stdio bridge for the **Wiki Anywhere** remote MCP server.

It reads newline-delimited JSON-RPC from stdin, forwards each message to the
remote Streamable HTTP endpoint with a bearer token, and writes the response
back on stdout. It has no dependencies beyond Node 20+.

## Usage

```bash
WIKI_ANYWHERE_TOKEN=apat_... npx wiki-anywhere-mcp \
  --url https://example.com/api/v2/mcp/wiki
```

Or flags:

```bash
wiki-anywhere-mcp --url https://example.com/api/v2/mcp/wiki --token apat_...
```

| Option | Env | Default |
|---|---|---|
| `--url` | `WIKI_ANYWHERE_URL` | `http://127.0.0.1:8811/api/v2/mcp/wiki` |
| `--token` | `WIKI_ANYWHERE_TOKEN` | required |
| `--protocol` | `WIKI_ANYWHERE_PROTOCOL` | `2026-07-28` |

Legacy `initialize`/`Mcp-Session-Id` responses are preserved, so 2025-era
clients work through the same bridge.
