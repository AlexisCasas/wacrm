// TLS adapter for disposable Supabase only; production requires HTTPS photo URLs.
import https from 'node:https'
import http from 'node:http'
import fs from 'node:fs'
const upstream = new URL(process.env.NEXT_PUBLIC_SUPABASE_URL)
if (upstream.protocol !== 'http:' || !['127.0.0.1', 'localhost'].includes(upstream.hostname)) throw new Error('not local Supabase')
https.createServer({ key: fs.readFileSync(process.argv[2]), cert: fs.readFileSync(process.argv[3]) }, (req, res) => {
  const proxy = http.request({ hostname: upstream.hostname, port: upstream.port, method: req.method, path: req.url, headers: { ...req.headers, host: upstream.host } }, (reply) => {
    res.writeHead(reply.statusCode, reply.headers)
    reply.pipe(res)
  })
  proxy.on('error', () => { if (!res.headersSent) res.writeHead(502); res.end() })
  req.pipe(proxy)
}).listen(54329, '127.0.0.1')
