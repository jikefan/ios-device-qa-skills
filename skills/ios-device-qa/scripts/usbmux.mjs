/**
 * Zero-dependency native macOS usbmuxd client for direct USB TCP forwarding to iOS devices.
 * Connects directly over `/var/run/usbmuxd` (no pymobiledevice3 / iproxy required).
 */
import http from 'node:http'
import net from 'node:net'

export const DEFAULT_USBMUX_SOCKET = '/var/run/usbmuxd'
const USBMUX_VERSION_PLIST = 1
const USBMUX_TYPE_PLIST = 8

export function htons(port) {
  const p = Number(port) & 0xffff
  return ((p & 0xff) << 8) | ((p >> 8) & 0xff)
}

export function encodePacket(plistXml, tag = 1) {
  const body = Buffer.from(plistXml, 'utf8')
  const hdr = Buffer.alloc(16)
  hdr.writeUInt32LE(16 + body.length, 0)
  hdr.writeUInt32LE(USBMUX_VERSION_PLIST, 4)
  hdr.writeUInt32LE(USBMUX_TYPE_PLIST, 8)
  hdr.writeUInt32LE(tag >>> 0, 12)
  return Buffer.concat([hdr, body])
}

function escapeXml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
}

function buildListDevicesPlist() {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0"><dict>',
    '<key>MessageType</key><string>ListDevices</string>',
    '<key>ClientVersionString</key><string>ios-device-qa</string>',
    '<key>ProgName</key><string>ios-device-qa</string>',
    '</dict></plist>',
  ].join('')
}

function buildConnectPlist(deviceId, port) {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0"><dict>',
    '<key>MessageType</key><string>Connect</string>',
    '<key>ClientVersionString</key><string>ios-device-qa</string>',
    '<key>ProgName</key><string>ios-device-qa</string>',
    `<key>DeviceID</key><integer>${Number(deviceId)}</integer>`,
    `<key>PortNumber</key><integer>${htons(port)}</integer>`,
    '</dict></plist>',
  ].join('')
}

function extractPlistString(xml, key) {
  const re = new RegExp(`<key>${escapeXml(key)}</key>\\s*<string>([^<]*)</string>`)
  const m = xml.match(re)
  return m ? m[1] : ''
}

function extractPlistInt(xml, key) {
  const re = new RegExp(`<key>${escapeXml(key)}</key>\\s*<integer>(-?\\d+)</integer>`)
  const m = xml.match(re)
  return m ? Number(m[1]) : null
}

export function parseListDevicesPlist(xml) {
  const out = []
  const propsRe = /<key>Properties<\/key>\s*<dict>([\s\S]*?)<\/dict>/g
  let match
  while ((match = propsRe.exec(xml)) !== null) {
    const block = match[1]
    const connectionType = extractPlistString(block, 'ConnectionType')
    if (connectionType !== 'USB') continue
    const deviceId = extractPlistInt(block, 'DeviceID')
    const udid = extractPlistString(block, 'SerialNumber') || extractPlistString(block, 'USBSerialNumber')
    if (deviceId !== null && udid) {
      out.push({ deviceId, udid, connectionType })
    }
  }
  return out
}

export function parseResultPlist(xml) {
  const msgType = extractPlistString(xml, 'MessageType')
  if (msgType !== 'Result') return null
  return extractPlistInt(xml, 'Number')
}

function normalizeUdid(udid) {
  return String(udid || '').replace(/-/g, '').toLowerCase()
}

function readOnePacket(sock, timeoutMs) {
  return new Promise((resolve, reject) => {
    let buf = Buffer.alloc(0)
    let settled = false
    const timer = setTimeout(() => {
      if (settled) return
      settled = true
      cleanup()
      const err = new Error('usbmuxd read timeout')
      err.code = 'USBMUX_TIMEOUT'
      reject(err)
    }, timeoutMs)

    function cleanup() {
      clearTimeout(timer)
      sock.off('data', onData)
      sock.off('error', onError)
      sock.off('close', onClose)
    }

    function onError(err) {
      if (settled) return
      settled = true
      cleanup()
      reject(err)
    }

    function onClose() {
      if (settled) return
      settled = true
      cleanup()
      const err = new Error('usbmuxd socket closed before response')
      err.code = 'USBMUX_CLOSED'
      reject(err)
    }

    function onData(chunk) {
      buf = Buffer.concat([buf, chunk])
      if (buf.length < 16) return
      const totalLen = buf.readUInt32LE(0)
      if (buf.length < totalLen) return
      if (settled) return
      settled = true
      cleanup()
      const payload = buf.subarray(16, totalLen).toString('utf8')
      const rest = buf.subarray(totalLen)
      resolve({ payload, rest })
    }

    sock.on('data', onData)
    sock.on('error', onError)
    sock.on('close', onClose)
  })
}

export async function listUsbDevices({ socketPath = DEFAULT_USBMUX_SOCKET, timeoutMs = 1500 } = {}) {
  let sock
  try {
    sock = await new Promise((resolve, reject) => {
      const s = net.createConnection(socketPath)
      const t = setTimeout(() => {
        s.destroy()
        const err = new Error('usbmuxd connect timeout')
        err.code = 'USBMUX_TIMEOUT'
        reject(err)
      }, timeoutMs)
      s.once('connect', () => {
        clearTimeout(t)
        resolve(s)
      })
      s.once('error', (err) => {
        clearTimeout(t)
        reject(err)
      })
    })
  } catch (err) {
    if (err && (err.code === 'ENOENT' || err.code === 'ECONNREFUSED' || err.code === 'EACCES')) {
      return []
    }
    return []
  }

  try {
    sock.write(encodePacket(buildListDevicesPlist(), 1))
    const { payload } = await readOnePacket(sock, timeoutMs)
    return parseListDevicesPlist(payload)
  } catch {
    return []
  } finally {
    sock.destroy()
  }
}

export async function connectUsbPort({
  udid = '',
  port = 18766,
  socketPath = DEFAULT_USBMUX_SOCKET,
  timeoutMs = 2000,
} = {}) {
  const devices = await listUsbDevices({ socketPath, timeoutMs: Math.min(timeoutMs, 1500) })
  if (!devices.length) {
    const err = new Error('No USB iOS device attached via usbmuxd')
    err.code = 'USB_NO_DEVICE'
    throw err
  }
  const targetNorm = normalizeUdid(udid)
  const dev = targetNorm
    ? devices.find((d) => normalizeUdid(d.udid) === targetNorm)
    : devices[0]
  if (!dev) {
    const err = new Error(`USB iOS device not found for udid=${udid}`)
    err.code = 'USB_NO_DEVICE'
    throw err
  }

  const sock = await new Promise((resolve, reject) => {
    const s = net.createConnection(socketPath)
    const t = setTimeout(() => {
      s.destroy()
      const err = new Error('usbmuxd connect timeout')
      err.code = 'USBMUX_UNAVAILABLE'
      reject(err)
    }, timeoutMs)
    s.once('connect', () => {
      clearTimeout(t)
      resolve(s)
    })
    s.once('error', (err) => {
      clearTimeout(t)
      const wrapped = new Error(`usbmuxd unavailable: ${err.message}`)
      wrapped.code = 'USBMUX_UNAVAILABLE'
      reject(wrapped)
    })
  })

  try {
    sock.write(encodePacket(buildConnectPlist(dev.deviceId, port), 2))
    const { payload, rest } = await readOnePacket(sock, timeoutMs)
    const resultCode = parseResultPlist(payload)
    if (resultCode !== 0) {
      sock.destroy()
      const err = new Error(`usbmuxd Connect refused (deviceId=${dev.deviceId}, port=${port}, result=${resultCode})`)
      err.code = 'USB_CONNECT_REFUSED'
      throw err
    }
    if (rest.length > 0) {
      sock.unshift(rest)
    }
    return sock
  } catch (err) {
    sock.destroy()
    throw err
  }
}

export async function requestOverUsb({
  udid = '',
  devicePort = 18766,
  localPort = 0,
  method = 'GET',
  path = '/health',
  headers = {},
  body = null,
  socketPath = DEFAULT_USBMUX_SOCKET,
  timeoutMs = 5000,
} = {}) {
  const payloadBuf = body === null || body === undefined
    ? null
    : Buffer.isBuffer(body)
      ? body
      : Buffer.from(String(body), 'utf8')

  const reqHeaders = { Connection: 'close', ...headers }
  if (payloadBuf !== null && reqHeaders['Content-Length'] === undefined) {
    reqHeaders['Content-Length'] = String(payloadBuf.length)
  }

  let sock = null
  if (!(localPort > 0)) {
    sock = await connectUsbPort({
      udid,
      port: devicePort,
      socketPath,
      timeoutMs: Math.min(timeoutMs, 2000),
    })
  }

  return new Promise((resolve, reject) => {
    let settled = false
    const reqOpts = localPort > 0
      ? { host: '127.0.0.1', port: localPort, method, path, headers: reqHeaders, timeout: timeoutMs }
      : {
          host: '127.0.0.1',
          port: devicePort,
          method,
          path,
          headers: reqHeaders,
          timeout: timeoutMs,
          createConnection: () => sock,
        }

    const req = http.request(reqOpts, (res) => {
      const chunks = []
      res.on('data', (c) => chunks.push(c))
      res.on('end', () => {
        if (settled) return
        settled = true
        const raw = Buffer.concat(chunks).toString('utf8')
        let json = null
        try {
          json = raw ? JSON.parse(raw) : null
        } catch {
          json = null
        }
        resolve({ status: res.statusCode || 0, body: raw, json })
      })
    })

    const timer = setTimeout(() => {
      if (settled) return
      settled = true
      req.destroy()
      if (sock) sock.destroy()
      const err = new Error(`USB HTTP request timeout after ${timeoutMs}ms`)
      err.code = 'USB_TIMEOUT'
      reject(err)
    }, timeoutMs)

    req.on('close', () => clearTimeout(timer))
    req.on('error', (err) => {
      clearTimeout(timer)
      if (settled) return
      settled = true
      if (sock) sock.destroy()
      reject(err)
    })

    if (payloadBuf !== null) {
      req.write(payloadBuf)
    }
    req.end()
  })
}
