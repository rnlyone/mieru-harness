// Loaded into Node before DSH (see acp.swift), together with --expose-internals.
//
// DSH reads a few Node internals through the native addon `node-addon-require-builtin`.
// Its binaries are built for macOS 15, and DSH cannot start without them. Node offers
// the same modules itself under --expose-internals, so use those and never load the
// addon: that is what lets DSH start on older macOS.
const Module = require('module')
const load = Module._load
const requireBuiltin = (id) => {
  if (!id.startsWith('internal/')) throw new Error(`not an internal module: ${id}`)
  return require(id)
}
const replacement = { requireBuiltin, isAllowedInternalId: (id) => id.startsWith('internal/'), getBindingInfo: () => ({}) }
replacement.default = replacement
Module._load = function (id, ...rest) {
  return id === 'node-addon-require-builtin' ? replacement : load.call(this, id, ...rest)
}

// "DeepSeek Messages transport failed" hides its cause. Log why a request to an API failed
// (never its headers or body) to stderr, which Mieru keeps and adds to bug reports.
if (typeof globalThis.fetch === 'function') {
  const realFetch = globalThis.fetch
  const describe = (e) => {
    const parts = []
    for (let x = e, depth = 0; x && depth < 4; x = x.cause, depth++) {
      parts.push([x.name, x.code, x.message].filter(Boolean).join(' '))
    }
    return parts.join(' <- ')
  }
  globalThis.fetch = async function (input, init) {
    const started = Date.now()
    let where = ''
    try {
      const u = new URL(typeof input === 'string' || input instanceof URL ? String(input) : input.url)
      where = `${(init && init.method) || 'GET'} ${u.host}${u.pathname}`
    } catch (_) {}
    try {
      const r = await realFetch.call(this, input, init)
      if (!r.ok && where) console.error(`[mieru] ${where} -> HTTP ${r.status} after ${Date.now() - started} ms`)
      return r
    } catch (e) {
      if (where && !(init && init.signal && init.signal.aborted)) {
        console.error(`[mieru] ${where} failed after ${Date.now() - started} ms: ${describe(e)}`)
      }
      throw e
    }
  }
}
