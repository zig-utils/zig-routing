// Build the shared library for every machine that the package supports.
import { cp, rm } from 'node:fs/promises'
import { join } from 'node:path'

const root = join(import.meta.dir, '..', '..', '..')
const targets = {
  'linux-x64': ['x86_64-linux-gnu.2.28', 'so'],
  'linux-arm64': ['aarch64-linux-gnu.2.28', 'so'],
  'darwin-x64': ['x86_64-macos.13.0', 'dylib'],
  'darwin-arm64': ['aarch64-macos.13.0', 'dylib'],
} as const

const wanted = process.argv.slice(2)
for (const [name, [target, suffix]] of Object.entries(targets)) {
  if (wanted.length !== 0 && !wanted.includes(name))
    continue
  const out = join(root, 'zig-out', 'prebuilds', name)
  const build = Bun.spawnSync(['zig', 'build', 'lib', `-Dtarget=${target}`, '-Doptimize=ReleaseFast', '-p', out], { cwd: root, stdout: 'inherit', stderr: 'inherit' })
  if (!build.success)
    process.exit(1)
  await cp(join(out, 'lib', `libzig_routing.${suffix}`), join(import.meta.dir, '..', 'prebuilds', name, `libzig_routing.${suffix}`), { dereference: true })
  await rm(out, { recursive: true })
}
