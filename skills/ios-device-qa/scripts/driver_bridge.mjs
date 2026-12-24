#!/usr/bin/env node
/**
 * Low-latency dual-transport control bridge for InteractiveDeviceDriverTests.
 *
 * Transport priority (when --transport auto, the default):
 * 1. Direct USB forwarding via native macOS usbmuxd (or --usb-local-port for iproxy / pymobiledevice3).
 * 2. Automatic fallback to Wi-Fi HTTP long-poll when USB forwarding is unavailable.
 *
 * Zero external dependencies (Node.js >= 18).
 *
 * Security:
 * - /cmd and /status are restricted to loopback clients (127.0.0.1 / ::1).
 * - /poll, /ack, and USB device endpoints require a shared token, never logged to stdout/stderr.
 */
import crypto from 'node:crypto'
import fs from 'node:fs'
import http from 'node:http'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { DEFAULT_USBMUX_SOCKET, requestOverUsb } from './usbmux.mjs'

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

export function createBridgeServer({
  token = crypto.randomBytes(16).toString('hex'),
  transport = 'auto',
  udid = '',
  usbDevicePort = 18766,
  usbLocalPort = 0,
  usbmuxSocket = DEFAULT_USBMUX_SOCKET,
} = {}) {
  const mode = ['auto', 'usb', 'wifi'].includes(transport) ? transport : 'auto'
  const queue = []
  const ackWaiters = new Map()
  const pollWaiters = []
  let lastPollMs = 0
  let lastUsbOkMs = 0
  let lastUsbProbeMs = 0
  let lastUsbProbeOk = false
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

  async function probeUsbHealth(force = false) {
    if (mode === 'wifi') return false
    const now = Date.now()
    if (!force && now - lastUsbProbeMs < 800) {
      return lastUsbProbeOk
    }
    lastUsbProbeMs = now
    try {
      const resp = await requestOverUsb({
        udid,
        devicePort: usbDevicePort,
        localPort: usbLocalPort,
        method: 'GET',
        path: '/health',
        headers: { 'X-Bridge-Token': token },
        socketPath: usbmuxSocket,
        timeoutMs: 400,
      })
      const ok = resp.status === 200 && Boolean(resp.json && resp.json.ok !== false)
      lastUsbProbeOk = ok
      if (ok) lastUsbOkMs = now
      return ok
    } catch {
      lastUsbProbeOk = false
      return false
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
      const usbConnected = await probeUsbHealth()
      const ageMs = lastPollMs ? Date.now() - lastPollMs : null
      const wifiConnected = ageMs !== null && ageMs < 8000
      const activeTransport = usbConnected ? 'usb' : (wifiConnected ? 'wifi' : 'none')
      sendJson(res, 200, {
        ok: true,
        connected: usbConnected || wifiConnected,
        transport: activeTransport,
        lastPollAgeMs: ageMs,
        pendingCount: queue.length,
        lastAck,
        usb: {
          mode,
          connected: usbConnected,
          devicePort: usbDevicePort,
          localPort: usbLocalPort,
          udid: udid || null,
          lastOkAgeMs: lastUsbOkMs ? Date.now() - lastUsbOkMs : null,
        },
        wifi: {
          connected: wifiConnected,
          lastPollAgeMs: ageMs,
        },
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

      // 1) Try direct USB forwarding first (unless explicitly restricted to wifi)
      if (mode !== 'wifi') {
        try {
          const resp = await requestOverUsb({
            udid,
            devicePort: usbDevicePort,
            localPort: usbLocalPort,
            method: 'POST',
            path: '/cmd',
            headers: {
              'Content-Type': 'application/json',
              'X-Bridge-Token': token,
            },
            body: JSON.stringify({ nonce, commands }),
            socketPath: usbmuxSocket,
            timeoutMs,
          })
          if (resp.status === 200 && resp.json) {
            lastUsbOkMs = Date.now()
            lastUsbProbeMs = lastUsbOkMs
            lastUsbProbeOk = true
            lastAck = resp.json
            sendJson(res, 200, { ok: true, nonce, transport: 'usb', ack: resp.json })
            return
          }
          if (mode === 'usb') {
            sendJson(res, 502, {
              ok: false,
              nonce,
              error: 'usb_unavailable',
              detail: `USB endpoint returned HTTP ${resp.status}`,
            })
            return
          }
        } catch (err) {
          lastUsbProbeOk = false
          lastUsbProbeMs = Date.now()
          if (mode === 'usb') {
            sendJson(res, 502, {
              ok: false,
              nonce,
              error: 'usb_unavailable',
              detail: err && err.message ? err.message : String(err),
            })
            return
          }
        }
      }

      // 2) Fallback (or explicit wifi mode): HTTP long-poll over LAN Wi-Fi
      queue.push({ nonce, commands })
      flushPollWaiter()

      if (!wait) {
        sendJson(res, 200, { ok: true, nonce, transport: 'wifi', queued: true })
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
        sendJson(res, 200, { ok: true, nonce, transport: 'wifi', ack: ackObj })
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
  const defaultCacheDir = process.env.IOS_QA_CACHE_DIR || path.join(os.homedir(), '.cache', 'ios-device-qa')
  const opts = {
    host: '0.0.0.0',
    port: 4189,
    token: process.env.DRIVER_BRIDGE_TOKEN || '',
    transport: process.env.DRIVER_TRANSPORT || 'auto',
    udid: process.env.UDID || '',
    usbDevicePort: Number(process.env.DRIVER_USB_PORT || 18766),
    usbLocalPort: Number(process.env.DRIVER_USB_LOCAL_PORT || 0),
    usbmuxSocket: process.env.USBMUXD_SOCKET || DEFAULT_USBMUX_SOCKET,
    stateFile: path.join(defaultCacheDir, 'bridge.json'),
    printTokenJson: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const a = argv[i]
    if (a === '--host') opts.host = argv[++i] || '0.0.0.0'
    else if (a === '--port') opts.port = Number(argv[++i] || 4189)
    else if (a === '--token') opts.token = argv[++i] || ''
    else if (a === '--transport') opts.transport = argv[++i] || 'auto'
    else if (a === '--udid') opts.udid = argv[++i] || ''
    else if (a === '--usb-device-port') opts.usbDevicePort = Number(argv[++i] || 18766)
    else if (a === '--usb-local-port') opts.usbLocalPort = Number(argv[++i] || 0)
    else if (a === '--usbmux-socket') opts.usbmuxSocket = argv[++i] || DEFAULT_USBMUX_SOCKET
    else if (a === '--state-file') opts.stateFile = argv[++i] || ''
    else if (a === '--no-state-file') opts.stateFile = ''
    else if (a === '--print-token-json') opts.printTokenJson = true
    else if (a === '--help' || a === '-h') {
      console.log('Usage: driver_bridge.mjs [--host 0.0.0.0] [--port 4189] [--transport auto|usb|wifi] [--udid id] [--usb-device-port 18766] [--usb-local-port 0] [--usbmux-socket path] [--state-file path|--no-state-file] [--print-token-json]')
      process.exit(0)
    }
  }
  return opts
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const opts = parseCliArgs(process.argv.slice(2))
  const { server, token } = createBridgeServer({
    ...(opts.token ? { token: opts.token } : {}),
    transport: opts.transport,
    udid: opts.udid,
    usbDevicePort: opts.usbDevicePort,
    usbLocalPort: opts.usbLocalPort,
    usbmuxSocket: opts.usbmuxSocket,
  })
  server.listen(opts.port, opts.host, () => {
    const addr = server.address()
    const port = typeof addr === 'object' && addr ? addr.port : opts.port
    const lanIp = detectLanIp()
    const info = {
      url: `http://127.0.0.1:${port}`,
      lanUrl: `http://${lanIp}:${port}`,
      port,
      pid: process.pid,
      transport: opts.transport,
      usbDevicePort: opts.usbDevicePort,
      usbLocalPort: opts.usbLocalPort,
    }
    if (opts.stateFile) {
      fs.mkdirSync(path.dirname(opts.stateFile), { recursive: true })
      fs.writeFileSync(opts.stateFile, JSON.stringify({ ...info, token }, null, 2) + '\n', { mode: 0o600 })
    }
    const cleanupState = () => {
      if (!opts.stateFile) return
      try {
        const cur = JSON.parse(fs.readFileSync(opts.stateFile, 'utf8'))
        if (cur && cur.pid === process.pid) {
          fs.unlinkSync(opts.stateFile)
        }
      } catch {}
    }
    const handleSignal = () => {
      cleanupState()
      server.close(() => process.exit(0))
      setTimeout(() => process.exit(0), 500).unref()
    }
    process.on('SIGINT', handleSignal)
    process.on('SIGTERM', handleSignal)
    if (opts.printTokenJson) {
      console.log(JSON.stringify({ ...info, token }))
    } else {
      console.log(`Driver bridge ready: local=${info.url} lan=${info.lanUrl} transport=${opts.transport} usbPort=${opts.usbDevicePort}`)
    }
  })
}
