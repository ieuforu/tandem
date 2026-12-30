import { readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { join, basename, dirname } from 'node:path'
import { parseCard } from './spec.ts'

try {
  const [, , input, output] = process.argv
  if (!input || !output?.endsWith('.html')) throw new Error('node emit.mjs card.json outputs/card.html')
  const source = readFileSync(input, 'utf8').trim().replaceAll('<', '\\u003c')
  const card = parseCard(source)
  const path = join(realpathSync(dirname(output)), basename(output))
  if (Buffer.byteLength(path) >= 1024 || /[\x00-\x1f\x7f]/.test(path) || basename(path).startsWith('.')) {
    throw new Error('请使用较短、非隐藏的预览路径')
  }
  writeFileSync(path, '<!--tandem-genui:v1-->\n' + source, { flag: 'wx', mode: 0o600 })
  console.log('\ue200visualize\ue202' + JSON.stringify({path, title: card.title}) + '\ue201')
} catch (error) {
  console.error(error.message)
  process.exitCode = 1
}
