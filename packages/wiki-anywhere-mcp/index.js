#!/usr/bin/env node
/**
 * Wiki Anywhere stdio bridge.
 *
 * Some MCP clients only speak stdio. This process reads newline-delimited
 * JSON-RPC on stdin, forwards each message to the remote Wiki Anywhere
 * endpoint, and writes the response back on stdout. It intentionally has no
 * dependencies: Node 20+ provides fetch.
 *
 * Config (environment or flags):
 *   WIKI_ANYWHERE_URL    default http://127.0.0.1:8811/api/v2/mcp/wiki
 *   WIKI_ANYWHERE_TOKEN  required bearer token
 *   WIKI_ANYWHERE_PROTOCOL default 2026-07-28
 */
import process from "node:process";
import readline from "node:readline";

function parseArgs(argv) {
  const config = {
    url: process.env.WIKI_ANYWHERE_URL || "http://127.0.0.1:8811/api/v2/mcp/wiki",
    token: process.env.WIKI_ANYWHERE_TOKEN || "",
    protocol: process.env.WIKI_ANYWHERE_PROTOCOL || "2026-07-28",
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--url") config.url = argv[++i];
    else if (arg === "--token") config.token = argv[++i];
    else if (arg === "--protocol") config.protocol = argv[++i];
    else if (arg === "--help" || arg === "-h") {
      console.log(
        "usage: wiki-anywhere-mcp [--url URL] [--token TOKEN] [--protocol 2026-07-28]",
      );
      process.exit(0);
    }
  }
  if (!config.token) {
    console.error(
      "wiki-anywhere-mcp: WIKI_ANYWHERE_TOKEN or --token is required",
    );
    process.exit(2);
  }
  return config;
}

const config = parseArgs(process.argv.slice(2));
let sessionId = null;

function write(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

function errorResponse(id, code, message) {
  return { jsonrpc: "2.0", id: id ?? null, error: { code, message } };
}

async function forward(message) {
  const method = typeof message.method === "string" ? message.method : "";
  const toolName =
    method === "tools/call" && typeof message.params?.name === "string"
      ? message.params.name
      : "";
  const protocol =
    message.params?._meta?.["io.modelcontextprotocol/protocolVersion"] ||
    message.params?.protocolVersion ||
    config.protocol;
  const headers = {
    "content-type": "application/json",
    accept: "application/json, text/event-stream",
    authorization: `Bearer ${config.token}`,
    "mcp-protocol-version": protocol,
  };
  if (method) headers["mcp-method"] = method;
  if (toolName) headers["mcp-name"] = toolName;
  if (sessionId) headers["mcp-session-id"] = sessionId;

  const response = await fetch(config.url, {
    method: "POST",
    headers,
    body: JSON.stringify(message),
  });
  const nextSession = response.headers.get("mcp-session-id");
  if (nextSession) sessionId = nextSession;
  if (response.status === 202 || response.status === 204) return;
  if (response.status === 401) {
    const challenge = response.headers.get("www-authenticate") || "";
    throw new Error(
      `authentication failed; run the OAuth flow and set WIKI_ANYWHERE_TOKEN (${challenge})`,
    );
  }
  if (!response.ok) {
    const text = await response.text();
    throw new Error(`HTTP ${response.status}: ${text.slice(0, 500)}`);
  }
  const contentType = response.headers.get("content-type") || "";
  if (contentType.includes("text/event-stream")) {
    const text = await response.text();
    for (const line of text.split("\n")) {
      if (!line.startsWith("data:")) continue;
      const payload = line.slice(5).trim();
      if (!payload || payload === "[DONE]") continue;
      try {
        write(JSON.parse(payload));
      } catch {
        // Ignore malformed keepalives; the next data frame is authoritative.
      }
    }
    return;
  }
  const body = await response.json();
  if (body !== null && body !== undefined) write(body);
}

const rl = readline.createInterface({ input: process.stdin });
let chain = Promise.resolve();

rl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let message;
  try {
    message = JSON.parse(trimmed);
  } catch {
    write(errorResponse(null, -32700, "parse error"));
    return;
  }
  // Serialize requests: a stdio client expects ordering, and a legacy
  // session's initialize must land before the next call.
  chain = chain
    .then(() => forward(message))
    .catch((error) => {
      write(errorResponse(message.id, -32603, String(error?.message || error)));
    });
});

rl.on("close", () => {
  chain.finally(() => process.exit(0));
});
