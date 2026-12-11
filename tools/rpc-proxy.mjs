#!/usr/bin/env node
// Local JSON-RPC proxy for Robinhood Chain that bypasses DNS hijacking.
//
// Indonesian ISPs (Internet Positif) hijack plain DNS for robinhood.com, so forge, cast,
// anvil and viem fail with certificate or name errors. This proxy resolves the upstream
// host through Cloudflare DNS-over-HTTPS and forwards requests with the correct SNI.
//
// Usage: node --env-file-if-exists=.env tools/rpc-proxy.mjs [upstream] [port]
// Env:   UPSTREAM_RPC_URL, RPC_PROXY_PORT (read from .env with the flag above).
// Then:  RPC_URL=http://127.0.0.1:8545 FOUNDRY_PROFILE=fork forge test
import http from "node:http";
import https from "node:https";

const upstream = new URL(
  process.argv[2] ?? process.env.UPSTREAM_RPC_URL ?? "https://rpc.mainnet.chain.robinhood.com",
);
const port = Number(process.argv[3] ?? process.env.RPC_PROXY_PORT ?? 8545);
const CACHE_MS = 5 * 60 * 1000;

let cached = { ip: "", at: 0 };

async function resolveIp(host) {
  if (cached.ip && Date.now() - cached.at < CACHE_MS) return cached.ip;
  const res = await fetch(`https://cloudflare-dns.com/dns-query?name=${host}&type=A`, {
    headers: { accept: "application/dns-json" },
  });
  if (!res.ok) throw new Error(`DoH lookup failed: HTTP ${res.status}`);
  const body = await res.json();
  const ip = body.Answer?.find((a) => a.type === 1)?.data;
  if (!ip) throw new Error(`DoH lookup returned no A record for ${host}`);
  cached = { ip, at: Date.now() };
  return ip;
}

function forward(ip, req, body) {
  return new Promise((resolve, reject) => {
    const out = https.request(
      {
        host: ip,
        servername: upstream.hostname,
        port: upstream.port || 443,
        path: upstream.pathname + upstream.search,
        method: req.method,
        headers: {
          host: upstream.host,
          "content-type": req.headers["content-type"] ?? "application/json",
          "content-length": body.length,
        },
        timeout: 60_000,
      },
      resolve,
    );
    out.on("timeout", () => out.destroy(new Error("upstream timeout")));
    out.on("error", reject);
    out.end(body);
  });
}

const server = http.createServer(async (req, res) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const body = Buffer.concat(chunks);
  try {
    const ip = await resolveIp(upstream.hostname);
    const up = await forward(ip, req, body);
    res.writeHead(up.statusCode ?? 502, {
      "content-type": up.headers["content-type"] ?? "application/json",
    });
    up.pipe(res);
  } catch (err) {
    cached = { ip: "", at: 0 };
    res.writeHead(502, { "content-type": "application/json" });
    res.end(
      JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32603, message: String(err) } }),
    );
  }
});

server.listen(port, "127.0.0.1", () => {
  console.log(`RPC proxy http://127.0.0.1:${port} -> ${upstream.href} (DNS via DoH)`);
});
