// SSH host entry point. The distribution provides the interpreter for this file.
import { Database } from 'bun:sqlite'
import { createHash, randomBytes } from 'node:crypto'
import { closeSync, constants, existsSync, openSync } from 'node:fs'
import { chmod, copyFile, lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, stat, symlink, writeFile } from 'node:fs/promises'
import { once } from 'node:events'
import { homedir, tmpdir } from 'node:os'
import { dirname, isAbsolute, join, resolve } from 'node:path'
import { spawn, spawnSync } from 'node:child_process'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

const script = fileURLToPath(import.meta.url)
const home = join(homedir(), '.local/share/cmux-devkit')
const hash = (data, algo = 'sha256', format = 'hex') => createHash(algo).update(data).digest(format)
const env = { ...process.env, LC_ALL: 'C' }
process.umask(0o077)

function run(exe, args, cwd) {
  const cmd = spawnSync(exe, args, { cwd, env, encoding: 'utf8', timeout: 30000 })
  if (cmd.error || cmd.status !== 0) throw cmd.error || Error(cmd.stderr.trim() || exe + ' failed')
  return cmd.stdout.replace(/\n$/, '')
}

async function readOptional(path) {
  try { return await readFile(path, 'utf8') }
  catch (error) { if (error.code === 'ENOENT') return ''; throw error }
}

// SQLite releases the interprocess write lock even when ssh disconnects or the process dies.
async function exclusive(path, action) {
  const db = new Database(path, { create: true })
  try {
    db.exec('PRAGMA busy_timeout=25000; BEGIN IMMEDIATE')
    return await action()
  } finally { db.close() }
}

async function healthy(port, root, build, guest) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) return false
  try {
    const response = await fetch('http://127.0.0.1:' + port + '/api/status' + (guest ? '?view=' + guest.token : ''), { signal: AbortSignal.timeout(850), redirect: 'error' })
    if (!response.ok) return false
    const status = await response.json()
    return status.name === 'git-graph' && status.root === root && status.clientBuild === build &&
      (guest ? status.container === guest.id && status.fullContainerGraph && status.containerRepositoryHistory : !status.container) && !status.initialSnapshot && status.fetchOnReload === true && status.liveHistory === true
  } catch { return false }
}

async function startServer(pkg, root, state, build, guest) {
  const runtimeEnv = { ...env, HOST: '127.0.0.1', NODE_ENV: 'production', GIT_GRAPH_ROOT: root,
    GIT_GRAPH_READY_FILE: join(state, 'ready-' + process.pid), GIT_GRAPH_PORT_STRATEGY: 'auto' }
  for (const key of ['GIT_GRAPH_REPOSITORIES_FILE', 'GIT_GRAPH_CONTAINER', 'GIT_GRAPH_CONTAINER_REPOSITORIES', 'GIT_GRAPH_VIEW_TOKEN', 'GIT_GRAPH_GUEST_EXECUTABLE']) delete runtimeEnv[key]
  if (guest) Object.assign(runtimeEnv, { GIT_GRAPH_CONTAINER: guest.id, GIT_GRAPH_VIEW_TOKEN: guest.token,
    GIT_GRAPH_GUEST_EXECUTABLE: guest.program, GIT_GRAPH_CONTAINER_REPOSITORIES: guest.registry })
  const log = openSync(join(state, 'server.log'), 'w', 0o600)
  let child
  try {
    child = spawn(join(pkg, 'bin/bun'), [join(pkg, 'dist/server/index.js'), root],
      { cwd: guest ? state : root, env: runtimeEnv, detached: true, stdio: ['ignore', log, log] })
  } finally { closeSync(log) }
  let failure
  child.once('error', error => { failure = error })
  try {
    const deadline = Date.now() + 15000
    while (Date.now() < deadline) {
      if (failure || child.exitCode !== null || child.signalCode) throw failure || Error('Git Graph stopped during startup')
      const port = Number(await readOptional(runtimeEnv.GIT_GRAPH_READY_FILE))
      if (port && await healthy(port, root, build, guest)) {
        child.unref()
        return { port, child }
      }
      await delay(100)
    }
    throw Error('Git Graph did not become ready within 15 seconds')
  } catch (error) { child.kill(); throw error }
  finally { await rm(runtimeEnv.GIT_GRAPH_READY_FILE, { force: true }) }
}

async function launch(request) {
  const pkg = resolve(dirname(script), '..')
  const build = hash(await readFile(join(pkg, 'dist/client/index.html')))
  if (request.client_build !== build || request.host_launcher !== hash(await readFile(script))) return { needs_gg: true }
  let cwd = request.cwd
  if (cwd === '~' || cwd.startsWith('~/')) cwd = join(homedir(), cwd.slice(1))
  if (!isAbsolute(cwd)) throw Error('Expected an absolute worktree path')
  let root, guest
  if (request.guest) {
    if (!/^[0-9a-f]{64}$/.test(request.guest) || !isAbsolute(request.program) || !request.program.endsWith('/nmux-guest')) throw Error('Invalid container')
    if (request.session) {
      if (!/^[0-9a-f]{32}$/.test(request.session)) throw Error('Invalid session')
      cwd = JSON.parse(run('docker', ['exec', request.guest, request.program, '--cwd', request.session, cwd]))
      if (typeof cwd !== 'string' || !isAbsolute(cwd)) throw Error('Invalid container working directory')
    }
    root = run('docker', ['exec', '-w', cwd, '-e', 'LC_ALL=C', request.guest, 'git', 'rev-parse', '--show-toplevel'])
    if (!isAbsolute(root)) throw Error('Invalid container repository')
    const registryDir = join(home, 'native-container-repositories', request.guest)
    await mkdir(registryDir, { recursive: true, mode: 0o700 })
    const registry = join(registryDir, 'repositories.json')
    await exclusive(join(registryDir, 'lock.sqlite'), async () => {
      const prior = join(home, 'container-repositories', request.guest, 'repositories.json')
      const paths = JSON.parse(await readOptional(registry) || await readOptional(prior) || '[]')
      if (!Array.isArray(paths) || !paths.every(p => typeof p === 'string' && isAbsolute(p))) throw Error('Invalid container repository history')
      if (!paths.includes(root) || !existsSync(registry)) {
        const temp = registry + '.' + process.pid
        await writeFile(temp, JSON.stringify([...new Set([...paths, root])]))
        await rename(temp, registry)
      }
    })
    guest = { id: request.guest, program: request.program, registry, token: '' }
  } else {
    try { root = run('git', ['-C', cwd, 'rev-parse', '--show-toplevel']) }
    catch (error) {
      if (!error.message.startsWith('fatal: not a git repository') || !(await stat(cwd)).isDirectory()) throw error
      root = await realpath(cwd)
    }
  }
  const state = join(homedir(), '.cache/cmux-devkit/host-graphs', hash(JSON.stringify([request.workspace, root, guest?.id])))
  await mkdir(state, { recursive: true, mode: 0o700 })
  return exclusive(join(state, 'lock.sqlite'), async () => {
    const saved = Number(await readOptional(join(state, 'port')))
    const ports = !guest && Array.isArray(request.open_ports) ? request.open_ports.slice(0, 8) : []
    if (guest) {
      guest.token = await readOptional(join(state, 'view'))
      if (!/^[a-f0-9]{48}$/.test(guest.token)) guest.token = randomBytes(24).toString('hex')
    }
    let port
    for (const candidate of new Set([...ports, saved])) {
      if (await healthy(candidate, root, build, guest)) { port = candidate; break }
    }
    if (!port) port = (await startServer(pkg, root, state, build, guest)).port
    await writeFile(join(state, 'port'), String(port))
    if (guest) await writeFile(join(state, 'view'), guest.token)
    return { url: 'http://127.0.0.1:' + port + (guest ? '?view=' + guest.token : ''), root }
  })
}

async function check(pkg) {
  const tmp = await mkdtemp(join(tmpdir(), 'nmux-gg-check-'))
  let server
  try {
    const repo = await realpath(tmp)
    // A Docker-only SSH host can serve the viewer without installing host Git.
    let head
    if (Bun.which('git')) {
      run('git', ['init', '-q', repo])
      run('git', ['-C', repo, '-c', 'user.name=nmux', '-c', 'user.email=nmux@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '--allow-empty', '-qm', 'check'])
      head = run('git', ['-C', repo, 'rev-parse', 'HEAD'])
    }
    const build = hash(await readFile(join(pkg, 'dist/client/index.html')))
    server = await startServer(pkg, repo, tmp, build)
    const base = 'http://127.0.0.1:' + server.port
    const response = await fetch(base + (head ? '/api/git/log?repo=&limit=1' : '/'), { signal: AbortSignal.timeout(5000) })
    if (!response.ok || (head ? (await response.json()).commits[0]?.fullHash !== head : hash(new Uint8Array(await response.arrayBuffer())) !== build)) {
      throw Error('Git Graph package check failed')
    }
  } finally {
    if (server && server.child.exitCode === null && !server.child.signalCode) {
      server.child.ref()
      const stopped = once(server.child, 'exit')
      server.child.kill()
      await stopped
    }
    await rm(tmp, { recursive: true, force: true })
  }
}

async function install(kit, target) {
  const manifest = JSON.parse(await readFile(join(kit, 'release.json'), 'utf8'))
  const dist = join(kit, 'gg-dist.tar.gz')
  const integrity = hash(await readFile(join(kit, target + '.tgz')), 'sha512', 'base64')
  if (integrity !== manifest.runtimes[target] || hash(await readFile(dist)) !== manifest.dist_sha256) throw Error('Invalid Git Graph package checksums')
  if (Bun.version !== manifest.bun) throw Error('Unexpected bundled Bun version')
  const releases = join(home, 'gg-releases')
  await mkdir(releases, { recursive: true, mode: 0o700 })
  await exclusive(join(home, '.gg-update.sqlite'), async () => {
    const active = join(home, 'gg')
    const existing = await lstat(active).catch(error => { if (error.code !== 'ENOENT') throw error })
    if (existing && !existing.isSymbolicLink()) throw Error('Existing gg directory must be kept: ' + active)
    const release = join(releases, hash(manifest.dist_sha256 + integrity))
    const stage = await mkdtemp(join(releases, '.install-'))
    try {
      const fresh = !existsSync(release)
      const pkg = fresh ? join(stage, 'package') : release
      if (fresh) {
        await mkdir(pkg)
        run('tar', ['-xzf', dist, '-C', pkg])
        await copyFile(process.execPath, join(pkg, 'bin/bun'), constants.COPYFILE_EXCL)
        await chmod(join(pkg, 'bin/bun'), 0o755)
        await writeFile(join(pkg, '.container-build'), join(release, 'bin/gg') + '\n')
        await writeFile(join(pkg, '.container-repository-history-v1'), '')
      }
      await check(pkg)
      if (fresh) await rename(pkg, release)
      await symlink(release, join(stage, 'active'))
      await symlink('gg/.container-build', join(stage, 'marker'))
      for (const flag of ['gg-live-history', 'gg-fetch-on-reload']) await writeFile(join(home, flag), '')
      await rename(join(stage, 'active'), active)
      await rename(join(stage, 'marker'), join(home, 'gg-container-build'))
    } finally { await rm(stage, { recursive: true, force: true }) }
  })
}

try {
  if (process.argv[2] === '--install') await install(resolve(process.argv[3]), process.argv[4])
  else console.log(JSON.stringify(await launch(await Bun.stdin.json())))
} catch (error) { console.error(error.message); process.exitCode = 1 }
