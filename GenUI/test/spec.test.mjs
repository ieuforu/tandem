import test from 'node:test'
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { parseCard } from '../../.agents/skills/tandem-genui/scripts/spec.ts'

const card = b => JSON.stringify({ title: '预览', blocks: [b] })
test('both example cards parse without dependencies', () => {
  for (const example of ['usage', 'estimate']) {
    const spec = parseCard(readFileSync('examples/' + example + '.json', 'utf8'))
    assert.equal(spec.blocks[0].options.length, 2)
  }
})
test('reject unsupported and inconsistent input', () => {
  for (const b of [
    {type:'script', text:'run()'},
    {type:'chart', style:'line', label:'x', labels:['a'], values:[1,2]},
    {type:'table', columns:['a','b'], rows:[[0]]},
    {type:'metrics', items:[{label:'x', value:{}}]},
    {type:'switch', label:'x', value:1, blocks:[]},
    {type:'slider', label:'x', min:1, max:3, step:0, value:2},
    {type:'tabs', options:['x','x'].map(label => ({label,blocks:[{type:'text',text:'ok'}]}))}
  ]) assert.throws(() => parseCard(card(b)))
})
test('bound bytes, document complexity and nested branches', () => {
  let b = {type:'text',text:'example'}
  assert.throws(() => parseCard(' '.repeat(131072) + card(b)))
  assert.throws(() => parseCard(JSON.stringify({title:'x',blocks:Array(41).fill(b)})))
  for (let n=0;n<5;n++) b = {type:'switch',label:'x',value:false,blocks:[b]}
  assert.throws(() => parseCard(card(b)))
})
test('emit one marker, keep user text inert and never overwrite a prior preview', () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(),'genui-')))
  try {
    const output = join(root,'测试.html'), input = join(root,'input.json')
    const text = '</script><button>hello</button>'
    writeFileSync(input, card({type:'text',text}))
    const emit = () => spawnSync(process.execPath, ['../.agents/skills/tandem-genui/scripts/emit.mjs', input, output], { encoding:'utf8' })
    const first = emit()
    assert.equal(first.status, 0, first.stderr)
    assert.equal(first.stdout.trim(), '\ue200visualize\ue202' + JSON.stringify({path:output,title:'预览'}) + '\ue201')
    const content = readFileSync(output,'utf8')
    assert.ok(content.startsWith('<!--tandem-genui:v1-->\n'))
    assert.ok(!content.includes('<button>'))
    assert.equal(parseCard(content.slice(content.indexOf('\n'))).blocks[0].text,text)
    writeFileSync(input,card({type:'text',text:'replacement'}))
    assert.notEqual(emit().status,0)
    assert.equal(readFileSync(output,'utf8'),content)
  } finally {
    rmSync(root, {recursive:true})
  }
})
