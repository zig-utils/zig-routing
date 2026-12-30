#!/usr/bin/env bun
// Load a server for hours and tell whether it keeps its memory, descriptors
// and mappings. Needs Linux, for /proc.
//
//   bun bench/soak.ts --zr zig-out/bin/zr --bundle DIR --corpus FILE [--corpus FILE ...]
//     [--hours 24] [--settle 4] [--connections 8] [--reload-minutes 20]
//     [--elevation DIR] [--seed 1] [--out bench/soak/NAME]
//
// The server runs on a copy of the bundle and changes to a second copy and back
// with every reload. Most requests come from the corpus as they are. The others
// have new costing options, or a client that hangs up before the answer.
import { appendFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { cpus, tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { parseArgs } from 'node:util'

const { values } = parseArgs({
  options: {
    'zr': { type: 'string', default: 'zig-out/bin/zr' },
    'bundle': { type: 'string' },
    'corpus': { type: 'string', multiple: true },
    'hours': { type: 'string', default: '24' },
    'settle': { type: 'string' },
    'connections': { type: 'string', default: '8' },
    'reload-minutes': { type: 'string', default: '20' },
    'elevation': { type: 'string' },
    'seed': { type: 'string', default: '1' },
    'out': { type: 'string', default: 'bench/soak/soak' },
  },
})
const { bundle, corpus: files } = values
if (!bundle || !files?.length) throw new Error('--bundle and --corpus are needed')
const hours = Number(values.hours)
const settle = values.settle === undefined ? hours / 6 : Number(values.settle)
const connections = Number(values.connections)
const reloadEvery = Number(values['reload-minutes']) * 60_000
if (!(hours > settle && settle >= 0 && connections > 0 && reloadEvery > 0)) throw new Error('the soak must last longer than it settles')

type Entry = { path: string, body: string, status?: number }
const entries: Entry[] = files.flatMap(file => readFileSync(file, 'utf8').split('\n').filter(line => line.startsWith('/')).map((line) => {
  const tab = line.indexOf('\t')
  return tab < 0 ? { path: line, body: '{}' } : { path: line.slice(0, tab), body: line.slice(tab + 1) }
}))
if (!entries.length) throw new Error('the corpus is empty')

// xorshift32, so that a seed gives the same mix again.
let state = Number(values.seed) >>> 0 || 1
function random(): number {
  state ^= state << 13
  state ^= state >>> 17
  state ^= state << 5
  return (state >>> 0) / 2 ** 32
}

function freePort(): number {
  const listener = Bun.listen({ hostname: '127.0.0.1', port: 0, socket: { data() {} } })
  const { port } = listener
  listener.stop(true)
  return port
}

const work = mkdtempSync(join(tmpdir(), 'zr-soak-'))
const link = join(work, 'current')
const copies = ['a', 'b'].map(name => join(work, name))
for (const copy of copies) cpSync(bundle, copy, { recursive: true, dereference: true })
function lead(to: string): void {
  symlinkSync(to, `${link}.new`)
  renameSync(`${link}.new`, link)
}
lead(copies[0]!)

const [port, admin] = [freePort(), freePort()]
writeFileSync(join(work, 'zr.json'), JSON.stringify({
  httpd: { service: { listen: `tcp://127.0.0.1:${port}` } },
  ...(values.elevation ? { additional_data: { elevation: values.elevation } } : {}),
  zig_routing: {
    bundle_path: link,
    admin_listen: `tcp://127.0.0.1:${admin}`,
    metric_preload: ['{"costing":"auto"}'],
    metric_disk_bytes: 2 ** 31,
    response_cache_bytes: 64 * 2 ** 20,
  },
}))
mkdirSync(dirname(values.out), { recursive: true })
const log = Bun.file(`${values.out}.log`)
const server = Bun.spawn([values.zr, '--config', join(work, 'zr.json'), 'serve'], { stdout: 'ignore', stderr: log })
const url = `http://127.0.0.1:${port}`

const counts = { answered: 0, refused: 0, changed: 0, hungUp: 0, failed: 0, reloads: 0 }
const failures: string[] = []
function fail(what: string): void {
  counts.failed += 1
  if (failures.length < 50) failures.push(what)
}

/** New options now and then make the server build a metric, or do without one. */
function withOptions(entry: Entry): string {
  const request = JSON.parse(entry.body)
  const costing = request.costing ?? 'auto'
  // From a pool, so that some come back within a minute and get a metric.
  const step = Math.floor(random() * 20) / 20
  const option = costing === 'bicycle' ? { use_hills: step } : costing === 'pedestrian' ? { walking_speed: 3 + 3 * step } : { use_tolls: step }
  request.costing_options = { ...request.costing_options, [costing]: { ...request.costing_options?.[costing], ...option } }
  return JSON.stringify(request)
}

let paused: Promise<void> | undefined
let done = false
let busy = 0

async function client(): Promise<void> {
  while (!done) {
    if (paused) {
      await paused
      continue
    }
    const entry = entries[Math.floor(random() * entries.length)]!
    const kind = random()
    const changed = kind < 0.05 && entry.body.includes('"costing"')
    const signal = kind > 0.98 ? AbortSignal.timeout(1 + Math.floor(random() * 20)) : undefined
    busy += 1
    try {
      const response = await fetch(url + entry.path, { method: 'POST', body: changed ? withOptions(entry) : entry.body, signal })
      await response.arrayBuffer()
      if (response.status >= 500 && response.status !== 501) fail(`${entry.path} ${response.status} ${entry.body.slice(0, 200)}`)
      else if (changed) counts.changed += 1
      else if (entry.status !== undefined && entry.status !== response.status) fail(`${entry.path} ${entry.status} before, now ${response.status} ${entry.body.slice(0, 200)}`)
      else {
        entry.status = response.status
        counts[response.status < 400 ? 'answered' : 'refused'] += 1
      }
    }
    catch (error) {
      if (signal?.aborted) counts.hungUp += 1
      else fail(`${entry.path} ${error} ${entry.body.slice(0, 200)}`)
    }
    finally {
      busy -= 1
    }
  }
}

type Sample = { minute: number, rss: number, anonymous: number, descriptors: number, mappings: number, scratch: number, metrics: number, guides: number, answers: number, requests: number }
const columns: (keyof Sample)[] = ['minute', 'rss', 'anonymous', 'descriptors', 'mappings', 'scratch', 'metrics', 'guides', 'answers', 'requests']
const samples: Sample[] = []
const table = `${values.out}.tsv`
writeFileSync(table, `${columns.join('\t')}\n`)

/** Look at the server while it has nothing to do. */
async function sample(minute: number): Promise<void> {
  let resume = () => {}
  paused = new Promise(resolve => resume = resolve)
  try {
    while (busy > 0) await Bun.sleep(5)
    const metrics = new Map((await (await fetch(`http://127.0.0.1:${admin}/metrics`)).text()).split('\n').filter(line => line && !line.startsWith('#')).map((line) => {
      const space = line.lastIndexOf(' ')
      return [line.slice(0, space), Number(line.slice(space + 1))] as const
    }))
    const proc = `/proc/${server.pid}`
    const status = readFileSync(`${proc}/status`, 'utf8')
    const kib = (name: string) => Number(status.match(new RegExp(`^${name}:\\s+(\\d+)`, 'm'))![1])
    const row: Sample = {
      minute: Math.round(minute * 10) / 10,
      rss: kib('VmRSS'),
      anonymous: kib('RssAnon'),
      // Those of the clients come and go with them.
      descriptors: readdirSync(`${proc}/fd`).length - (metrics.get('zr_http_open_connections') ?? 0),
      mappings: readFileSync(`${proc}/maps`, 'utf8').trimEnd().split('\n').length,
      scratch: metrics.get('zr_request_memory_peak_bytes') ?? 0,
      metrics: (metrics.get('zr_metric_cache_bytes') ?? 0) + (metrics.get('zr_metric_cache_file_bytes') ?? 0),
      guides: metrics.get('zr_guide_cache_bytes') ?? 0,
      answers: metrics.get('zr_response_cache_bytes') ?? 0,
      requests: counts.answered + counts.refused + counts.changed + counts.hungUp,
    }
    samples.push(row)
    appendFileSync(table, `${columns.map(name => row[name]).join('\t')}\n`)
  }
  finally {
    paused = undefined
    resume()
  }
}

/** What a straight line through the samples gains over their time, and its mean. */
function growth(rows: Sample[], name: keyof Sample): { gain: number, mean: number } {
  const mean = (list: number[]) => list.reduce((sum, value) => sum + value, 0) / list.length
  const x = rows.map(row => row.minute)
  const y = rows.map(row => row[name])
  const [mx, my] = [mean(x), mean(y)]
  const spread = x.reduce((sum, value) => sum + (value - mx) ** 2, 0)
  const slope = spread ? x.reduce((sum, value, i) => sum + (value - mx) * (y[i]! - my), 0) / spread : 0
  return { gain: slope * (x.at(-1)! - x[0]!), mean: my }
}

function median(rows: Sample[], name: keyof Sample): number {
  const list = rows.map(row => row[name]).sort((a, b) => a - b)
  return list[Math.floor(list.length / 2)]!
}

let passed = false
try {
  for (let i = 0; !(await fetch(`${url}/status`).then(r => r.ok, () => false)); i++) {
    if (i > 600 || server.exitCode !== null) throw new Error(`the server did not start, see ${values.out}.log`)
    await Bun.sleep(500)
  }
  const start = performance.now()
  const clients = Array.from({ length: connections }, client)
  let reloadAt = reloadEvery
  for (let minute = 1; minute <= hours * 60; minute++) {
    await Bun.sleep(Math.max(0, start + minute * 60_000 - performance.now()))
    if (server.exitCode !== null || server.signalCode !== null) throw new Error(`the server ended with ${server.signalCode ?? server.exitCode} after ${minute} minutes, see ${values.out}.log`)
    await sample((performance.now() - start) / 60_000)
    if (performance.now() - start >= reloadAt) {
      reloadAt += reloadEvery
      counts.reloads += 1
      lead(copies[counts.reloads % 2]!)
      server.kill('SIGHUP')
    }
  }
  done = true
  await Promise.all(clients)

  const kept = samples.filter(row => row.minute > settle * 60)
  const quarter = Math.max(1, Math.floor(kept.length / 4))
  const [first, last] = [kept.slice(0, quarter), kept.slice(-quarter)]
  const verdicts = {
    rss: growth(kept, 'rss'),
    anonymous: growth(kept, 'anonymous'),
    descriptors: median(last, 'descriptors') - median(first, 'descriptors'),
    mappings: growth(kept, 'mappings'),
  }
  server.kill('SIGTERM')
  const code = await server.exited
  if (code !== 0) fail(`the server ended with ${code}`)
  passed = verdicts.rss.gain < 0.01 * verdicts.rss.mean && verdicts.descriptors <= 0
    && verdicts.mappings.gain < 0.01 * verdicts.mappings.mean && counts.failed === 0
  const report = {
    passed,
    hours,
    settle_hours: settle,
    cpu: cpus()[0]?.model,
    cpus: cpus().length,
    connections,
    corpora: files.map(file => file.split('/').at(-1)),
    seed: Number(values.seed),
    counts,
    // KiB, over the hours after the server settled.
    growth: verdicts,
    failures,
  }
  writeFileSync(`${values.out}.json`, `${JSON.stringify(report, null, 2)}\n`)
  const share = ({ gain, mean }: { gain: number, mean: number }) => `${(100 * gain / mean).toFixed(2)}% of ${Math.round(mean)}`
  console.log(`${passed ? 'passed' : 'FAILED'}: ${samples.at(-1)!.requests} requests in ${hours} h, ${counts.failed} failed, ${counts.reloads} reloads`)
  console.log(`growth after ${settle} h: RSS ${share(verdicts.rss)} KiB, private memory ${share(verdicts.anonymous)} KiB, descriptors ${verdicts.descriptors}, mappings ${share(verdicts.mappings)}`)
  for (const what of failures.slice(0, 10)) console.log(`  ${what}`)
}
finally {
  done = true
  if (server.exitCode === null && server.signalCode === null) server.kill('SIGKILL')
  if (existsSync(work)) rmSync(work, { recursive: true })
}
process.exit(passed ? 0 : 1)
