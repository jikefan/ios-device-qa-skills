#!/usr/bin/env node
/**
 * Generic LAN reverse-proxy + static bundle overlay + WebSocket proxy + loopback-only chaos injector.
 * Zero external dependencies (Node.js >= 18).
 *
 * Security hygiene: NEVER logs or persists Authorization, Cookie, Set-Cookie, or token fields.
 */
import fs from 'node:fs'
import http from 'node:http'
import https from 'node:https'
import net from 'node:net'
import path from 'node:path'
import tls from 'node:tls'
import { fileURLToPath } from 'node:url'

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
  '.woff2': 'font/woff2',
  '.woff': 'font/woff',
  '.ttf': 'font/ttf',
  '.mp3': 'audio/mpeg',
  '.wav': 'audio/wav',
}

function isLoopback(addr = '') {
  return addr === '127.0.0.1' || addr === '::1' || addr === '::ffff:127.0.0.1'
}

function readJsonBody(req) {
  return new Promise((resolve) => {
    const chunks = []
    req.on('data', (c) => chunks.push(c))
    req.on('end', () => {
      if (!chunks.length) return resolve({})
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')))
      } catch {
        resolve({})
      }
    })
  })
}

function sendJson(res, status, obj) {
  const body = Buffer.from(JSON.stringify(obj))
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': String(body.length),
  })
  res.end(body)
}

function sanitizeErrorBody(buf) {
  try {
    const parsed = JSON.parse(buf.toString('utf8'))
    const safe = {}
    for (const key of ['code', 'message', 'detail', 'error']) {
      if (parsed && typeof parsed[key] !== 'undefined') safe[key] = parsed[key]
    }
    return JSON.stringify(safe)
  } catch {
    return buf.toString('utf8').replace(/bearer\s+\S+/gi, 'bearer [REDACTED]').slice(0, 180)
  }
}

export function createProxyServer({
  distDir,
  upstreamOrigin,
  basePath = '/app',
  proxyPrefixes = ['/api/', '/ws', '/matchmake', '/health'],
  logger = console.log,
}) {
  const upstream = new URL(upstreamOrigin)
  const resolvedDist = distDir ? path.resolve(distDir) : ''
  const normBase = basePath === '/' ? '' : basePath.replace(/\/+$/, '')

  let throttleRule = null
  const faultRules = []
  const recentErrors = []
  const activeWsSockets = new Set()

  function shouldProxy(pathname) {
    return proxyPrefixes.some((pfx) => pathname === pfx || pathname.startsWith(pfx))
  }

  function matchFault(pathname) {
    for (let i = 0; i < faultRules.length; i += 1) {
      const rule = faultRules[i]
      if (!rule.pathPrefix || pathname.startsWith(rule.pathPrefix)) {
        if (typeof rule.remaining === 'number') {
          if (rule.remaining <= 0) continue
          rule.remaining -= 1
        }
        return rule
      }
    }
    return null
  }

  function serveStatic(res, filePath) {
    const ext = path.extname(filePath).toLowerCase()
    res.writeHead(200, {
      'Content-Type': MIME[ext] || 'application/octet-stream',
      'Cache-Control': ext === '.html' ? 'no-store' : 'public, max-age=60',
      'Access-Control-Allow-Origin': '*',
    })
    fs.createReadStream(filePath).pipe(res)
  }

  function proxyHttp(req, res, pathname) {
    const fault = matchFault(pathname)
    const doSend = () => {
      if (fault) {
        const status = Number(fault.status || 502)
        const payload = fault.body ?? { error: 'injected_fault', status }
        recentErrors.push({ path: pathname, status, injected: true, ts: new Date().toISOString() })
        if (recentErrors.length > 50) recentErrors.shift()
        logger(`[FAULT] ${req.method} ${pathname} -> ${status}`)
        sendJson(res, status, payload)
        return
      }

      const headers = { ...req.headers, host: upstream.host, origin: upstream.origin }
      if (headers.referer) headers.referer = `${upstream.origin}${normBase || ''}/`
      const transport = upstream.protocol === 'https:' ? https : http
      const upstreamReq = transport.request(
        {
          protocol: upstream.protocol,
          hostname: upstream.hostname,
          port: upstream.port || (upstream.protocol === 'https:' ? 443 : 80),
          method: req.method,
          path: req.url,
          headers,
        },
        (upstreamRes) => {
          const outHeaders = { ...upstreamRes.headers }
          outHeaders['access-control-allow-origin'] = req.headers.origin || '*'
          outHeaders['access-control-allow-credentials'] = 'true'
          const status = upstreamRes.statusCode || 502
          if (status >= 400) {
            const chunks = []
            upstreamRes.on('data', (c) => chunks.push(c))
            upstreamRes.on('end', () => {
              const buf = Buffer.concat(chunks)
              const safeErr = sanitizeErrorBody(buf)
              recentErrors.push({ path: pathname, status, injected: false, ts: new Date().toISOString() })
              if (recentErrors.length > 50) recentErrors.shift()
              logger(`[ERR] ${req.method} ${pathname} -> ${status} ${safeErr}`)
              res.writeHead(status, outHeaders)
              res.end(buf)
            })
            return
          }
          res.writeHead(status, outHeaders)
          upstreamRes.pipe(res)
        },
      )
      upstreamReq.on('error', (err) => {
        logger(`[PROXY_ERR] ${req.method} ${pathname}: ${err.message}`)
        if (!res.headersSent) sendJson(res, 502, { error: 'proxy_failed', message: err.message })
      })
      req.pipe(upstreamReq)
    }

    if (throttleRule && (!throttleRule.pathPrefix || pathname.startsWith(throttleRule.pathPrefix))) {
      const delay = Math.max(0, Number(throttleRule.delayMs || 0))
      if (delay > 0) {
        setTimeout(doSend, delay)
        return
      }
    }
    doSend()
  }

  const server = http.createServer(async (req, res) => {
    const reqUrl = new URL(req.url || '/', 'http://127.0.0.1')
    const pathname = decodeURIComponent(reqUrl.pathname)

    // Loopback-only chaos / diagnostics endpoints.
    if (pathname.startsWith('/__qa/')) {
      if (!isLoopback(req.socket.remoteAddress || '')) {
        sendJson(res, 403, { ok: false, error: 'loopback_only' })
        return
      }
      if (pathname === '/__qa/status' && req.method === 'GET') {
        sendJson(res, 200, {
          ok: true,
          upstream: upstream.origin,
          distDir: resolvedDist,
          activeWs: activeWsSockets.size,
          throttle: throttleRule,
          faults: faultRules,
          recentErrors,
        })
        return
      }
      if (pathname === '/__qa/throttle' && req.method === 'POST') {
        const body = await readJsonBody(req)
        throttleRule = {
          delayMs: Math.max(0, Number(body.delayMs || 0)),
          pathPrefix: String(body.pathPrefix || ''),
        }
        sendJson(res, 200, { ok: true, throttle: throttleRule })
        return
      }
      if (pathname === '/__qa/fault' && req.method === 'POST') {
        const body = await readJsonBody(req)
        const rule = {
          status: Number(body.status || 502),
          pathPrefix: String(body.pathPrefix || ''),
          remaining: typeof body.count === 'number' ? body.count : null,
          body: body.body ?? { error: 'injected_fault', status: Number(body.status || 502) },
        }
        faultRules.push(rule)
        sendJson(res, 200, { ok: true, rule, totalFaults: faultRules.length })
        return
      }
      if (pathname === '/__qa/drop-ws' && req.method === 'POST') {
        let dropped = 0
        for (const sock of activeWsSockets) {
          try {
            sock.destroy()
            dropped += 1
          } catch {}
        }
        activeWsSockets.clear()
        sendJson(res, 200, { ok: true, dropped })
        return
      }
      if (pathname === '/__qa/reset' && req.method === 'POST') {
        throttleRule = null
        faultRules.length = 0
        recentErrors.length = 0
        sendJson(res, 200, { ok: true })
        return
      }
      sendJson(res, 404, { ok: false, error: 'unknown_qa_endpoint' })
      return
    }

    if (req.method === 'OPTIONS') {
      res.writeHead(204, {
        'Access-Control-Allow-Origin': req.headers.origin || '*',
        'Access-Control-Allow-Methods': 'GET,POST,PUT,PATCH,DELETE,OPTIONS',
        'Access-Control-Allow-Headers': req.headers['access-control-request-headers'] || '*',
        'Access-Control-Allow-Credentials': 'true',
      })
      res.end()
      return
    }

    logger(`[REQ] ${req.method} ${pathname}`)

    if (shouldProxy(pathname) || !resolvedDist) {
      proxyHttp(req, res, pathname)
      return
    }

    let rel = pathname
    if (normBase && (rel === normBase || rel.startsWith(`${normBase}/`))) {
      rel = rel.slice(normBase.length) || '/index.html'
    }
    if (rel === '/') rel = '/index.html'

    const candidate = path.normalize(path.join(resolvedDist, rel))
    if (candidate.startsWith(resolvedDist) && fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
      serveStatic(res, candidate)
      return
    }

    if ((req.headers.accept || '').includes('text/html') || !path.extname(rel)) {
      const idx = path.join(resolvedDist, 'index.html')
      if (fs.existsSync(idx)) {
        serveStatic(res, idx)
        return
      }
    }
    proxyHttp(req, res, pathname)
  })

  server.on('upgrade', (req, clientSocket, head) => {
    const port = Number(upstream.port || (upstream.protocol === 'https:' ? 443 : 80))
    const onConnect = (upstreamSocket) => {
      activeWsSockets.add(clientSocket)
      activeWsSockets.add(upstreamSocket)
      const cleanup = () => {
        activeWsSockets.delete(clientSocket)
        activeWsSockets.delete(upstreamSocket)
      }
      clientSocket.on('close', cleanup)
      upstreamSocket.on('close', cleanup)

      let headerLines = `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n`
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        const k = req.rawHeaders[i]
        const v = req.rawHeaders[i + 1]
        if (k.toLowerCase() === 'host') headerLines += `Host: ${upstream.host}\r\n`
        else if (k.toLowerCase() === 'origin') headerLines += `Origin: ${upstream.origin}\r\n`
        else headerLines += `${k}: ${v}\r\n`
      }
      headerLines += '\r\n'
      upstreamSocket.write(headerLines)
      if (head && head.length) upstreamSocket.write(head)
      clientSocket.pipe(upstreamSocket)
      upstreamSocket.pipe(clientSocket)
    }

    const upstreamSocket = upstream.protocol === 'https:'
      ? tls.connect({ host: upstream.hostname, port, servername: upstream.hostname }, () => onConnect(upstreamSocket))
      : net.connect({ host: upstream.hostname, port }, () => onConnect(upstreamSocket))

    upstreamSocket.on('error', (err) => {
      logger(`[WS_ERR] ${req.url?.split('?')[0] || '/'}: ${err.message}`)
      clientSocket.destroy()
    })
    clientSocket.on('error', () => upstreamSocket.destroy())
  })

  return server
}

function parseCliArgs(argv) {
  const opts = {
    distDir: '',
    upstreamOrigin: '',
    port: 4173,
    host: '0.0.0.0',
    basePath: '/app',
    proxyPrefixes: ['/api/', '/ws', '/matchmake', '/health'],
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--dist') opts.distDir = argv[++i] || ''
    else if (arg === '--upstream') opts.upstreamOrigin = argv[++i] || ''
    else if (arg === '--port') opts.port = Number(argv[++i] || 4173)
    else if (arg === '--host') opts.host = argv[++i] || '0.0.0.0'
    else if (arg === '--base-path') opts.basePath = argv[++i] || '/app'
    else if (arg === '--proxy-prefix') {
      opts.proxyPrefixes = String(argv[++i] || '').split(',').map((s) => s.trim()).filter(Boolean)
    } else if (arg === '--help' || arg === '-h') {
      console.log(
        'Usage: qa_proxy.mjs --upstream <https://staging.example.com> [--dist <dir>] [--port 4173] [--host 0.0.0.0] [--base-path /app] [--proxy-prefix /api/,/ws,/matchmake]',
      )
      process.exit(0)
    }
  }
  return opts
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const opts = parseCliArgs(process.argv.slice(2))
  if (!opts.upstreamOrigin) {
    console.error('Error: --upstream is required.')
    process.exit(2)
  }
  const server = createProxyServer(opts)
  server.listen(opts.port, opts.host, () => {
    console.log(
      `QA proxy ready: http://${opts.host}:${opts.port} dist=${opts.distDir || '(none)'} upstream=${opts.upstreamOrigin}`,
    )
  })
}
