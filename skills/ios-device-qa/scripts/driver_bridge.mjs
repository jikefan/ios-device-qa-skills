#!/usr/bin/env node
/**
 * Low-latency HTTP long-poll control bridge for InteractiveDeviceDriverTests.
 * Eliminates repeated `xcrun devicectl device copy` calls competing with USB capture.
 * Zero external dependencies (Node.js >= 18).
 *
 * Security:
 * - /cmd and /status are restricted to loopback clients (127.0.0.1 / ::1).
 * - /poll and /ack require a shared token, never logged to stdout/stderr.
 */
import crypto from 'node:crypto'
import fs from 'node:fs'
import http from 'node:http'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

function isLoopback(addr = '') {
  return addr === '127.0.0.1' || addr === '::1' || addr === '::ffff:127.0.0.1'
}

function detectLanIp() {
  const nets = os.networkInterfaces()
  for (const entries of Object.values(nets)) {
    for (const info of entries || []) {
      if (info && info.family === 'IPv4' && !info.internal) {
        return info.address
      }
    }
  }
  return '127.0.0.1'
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

export function createBridgeServer({ token = crypto.randomBytes(16).toString('hex') } = {}) {
  const queue = []
  const ackWaiters = new Map()
  const pollWaiters = []
  let lastPollMs = 0
  let lastAck = null

  function checkToken(reqUrl, req) {
    const provided = reqUrl.searchParams.get('token') || req.headers['x-bridge-token'] || ''
    return provided.length > 0 && provided === token
  }

  function flushPollWaiter() {
    while (pollWaiters.length > 0 && queue.length > 0) {
      const waiter = pollWaiters.shift()
      clearTimeout(waiter.timer)
      const batch = queue.shift()
      sendJson(waiter.res, 200, batch)
    }
  }

  const server = http.createServer(async (req, res) => {
    const reqUrl = new URL(req.url || '/', 'http://127.0.0.1')
    const pathname = reqUrl.pathname

    if (pathname === '/status' && req.method === 'GET') {
      if (!isLoopback(req.socket.remoteAddress || '')) {
        sendJson(res, 403, { ok: false, error: 'loopback_only' })
        return
      }
      const ageMs = lastPollMs ? Date.now() - lastPollMs : null
      sendJson(res, 200, {
        ok: true,
        connected: ageMs !== null && ageMs < 8000,
        lastPollAgeMs: ageMs,
        pendingCount: queue.length,
        lastAck,
      })
      return
    }

    if (pathname === '/cmd' && req.method === 'POST') {
      if (!isLoopback(req.socket.remoteAddress || '')) {
        sendJson(res, 403, { ok: false, error: 'loopback_only' })
        return
      }
      const body = await readJsonBody(req)
      const commands = Array.isArray(body.commands) ? body.commands.map(String) : []
      if (!commands.length) {
        sendJson(res, 400, { ok: false, error: 'empty_commands' })
        return
      }
      const nonce = String(body.nonce || `${Date.now()}${Math.floor(Math.random() * 10000)}`)
      const wait = reqUrl.searchParams.get('wait') === '1'
      const timeoutMs = Math.max(500, Math.min(120000, Number(reqUrl.searchParams.get('timeoutMs') || 15000)))

      queue.push({ nonce, commands })
      flushPollWaiter()

      if (!wait) {
        sendJson(res, 200, { ok: true, nonce, queued: true })
        return
      }

      const timer = setTimeout(() => {
        if (ackWaiters.has(nonce)) {
          ackWaiters.delete(nonce)
          sendJson(res, 504, { ok: false, nonce, error: 'ack_timeout' })
        }
      }, timeoutMs)

      ackWaiters.set(nonce, (ackObj) => {
        clearTimeout(timer)
        sendJson(res, 200, { ok: true, nonce, ack: ackObj })
      })
      req.on('close', () => {
        if (ackWaiters.has(nonce)) {
          clearTimeout(timer)
          ackWaiters.delete(nonce)
        }
      })
      return
    }

    if (pathname === '/poll' && req.method === 'GET') {
      if (!checkToken(reqUrl, req)) {
        sendJson(res, 401, { ok: false, error: 'unauthorized' })
        return
      }
      lastPollMs = Date.now()
      if (queue.length > 0) {
        sendJson(res, 200, queue.shift())
        return
      }
      const timeoutMs = Math.max(200, Math.min(15000, Number(reqUrl.searchParams.get('timeoutMs') || 3500)))
      const waiter = { res, timer: null }
      waiter.timer = setTimeout(() => {
        const idx = pollWaiters.indexOf(waiter)
        if (idx >= 0) pollWaiters.splice(idx, 1)
        if (!res.headersSent) {
          res.writeHead(204)
          res.end()
        }
      }, timeoutMs)
      pollWaiters.push(waiter)
      req.on('close', () => {
        clearTimeout(waiter.timer)
        const idx = pollWaiters.indexOf(waiter)
        if (idx >= 0) pollWaiters.splice(idx, 1)
      })
      return
    }

    if (pathname === '/ack' && req.method === 'POST') {
      if (!checkToken(reqUrl, req)) {
        sendJson(res, 401, { ok: false, error: 'unauthorized' })
        return
      }
      const ackObj = await readJsonBody(req)
      lastPollMs = Date.now()
      lastAck = ackObj
      const nonce = String(ackObj.nonce || '')
      if (nonce && ackWaiters.has(nonce)) {
        const resolve = ackWaiters.get(nonce)
        ackWaiters.delete(nonce)
        resolve(ackObj)
      }
      sendJson(res, 200, { ok: true })
      return
    }

    sendJson(res, 404, { ok: false, error: 'not_found' })
  })

  return { server, token }
}

function parseCliArgs(argv) {
  const opts = {
    host: '0.0.0.0',
    port: 4189,
    token: process.env.DRIVER_BRIDGE_TOKEN || '',
    stateFile: '',
    printTokenJson: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i]
    if (a === '--host') opts.host = argv[++i] || '0.0.0.0'
    else if (a === '--port') opts.port = Number(argv[++i] || 4189)
    else if (a === '--token') opts.token = argv[++i] || ''
    else if (a === '--state-file') opts.stateFile = argv[++i] || ''
    else if (a === '--print-token-json') opts.printTokenJson = true
    else if (a === '--help' || a === '-h') {
      console.log('Usage: driver_bridge.mjs [--host 0.0.0.0] [--port 4189] [--state-file path] [--print-token-json]')
      process.exit(0)
    }
  }
  return opts
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const opts = parseCliArgs(process.argv.slice(2))
  const { server, token } = createBridgeServer(opts.token ? { token: opts.token } : {})
  server.listen(opts.port, opts.host, () => {
    const addr = server.address()
    const port = typeof addr === 'object' && addr ? addr.port : opts.port
    const lanIp = detectLanIp()
    const info = {
      url: `http://127.0.0.1:${port}`,
      lanUrl: `http://${lanIp}:${port}`,
      port,
    }
    if (opts.stateFile) {
      fs.mkdirSync(path.dirname(opts.stateFile), { recursive: true })
      fs.writeFileSync(opts.stateFile, JSON.stringify({ ...info, token }, null, 2) + '\n', { mode: 0o600 })
    }
    if (opts.printTokenJson) {
      console.log(JSON.stringify({ ...info, token }))
    } else {
      console.log(`Driver bridge ready: local=${info.url} lan=${info.lanUrl}`)
    }
  })
}
