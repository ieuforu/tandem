import { useState } from 'react'
import { createRoot } from 'react-dom/client'
import { parseCard, type Block, type Card } from '../../.agents/skills/tandem-genui/scripts/spec.ts'
import { Chart, DataTable, Metrics } from './data'
import { Hint, Reset, Select, Slider, Switch, Tabs } from './controls'

type State = Record<string, number | boolean>
const format = new Intl.NumberFormat(undefined, { maximumFractionDigits: 6 })

function Preview({card}: {card: Card}) {
  // Structural paths are scoped to an immutable document. Keep values, not
  // off-screen DOM trees, when a tab or collapsible section is hidden.
  const [state, setState] = useState<State>({})
  const [generation, reset] = useState(0)
  const [changedGroup, setChangedGroup] = useState<string>()
  function render(b: Block, path: string) {
    const change = (value: number | boolean) => {
      if (b.type !== 'slider') setChangedGroup(path)
      setState(prev => ({ ...prev, [path]: value }))
    }
    switch (b.type) {
      case 'text': return <p className="whitespace-pre-wrap">{b.text}</p>
      case 'metrics': return <Metrics items={b.items} />
      case 'chart': return <Chart {...b} />
      case 'table': return <DataTable {...b} />
      case 'switch': {
        const checked = Boolean(state[path] ?? b.value)
        return <>
          <Switch label={b.label} checked={checked} onChange={change} />
          {checked && group(b.blocks, path)}
        </>
      }
      case 'select':
      case 'tabs': {
        const index = Number(state[path] ?? 0)
        const labels = b.options.map(o => o.label)
        return <>
          {b.type === 'tabs'
            ? <Tabs labels={labels} value={index} onChange={change} />
            : <Select label={b.label} options={labels} value={labels[index]}
                onChange={value => change(labels.indexOf(value))} />}
          {group(b.options[index].blocks, path + '/' + index)}
        </>
      }
      case 'slider': {
        const value = Number(state[path] ?? b.value)
        const r = b.result
        return <>
          <Slider {...b} value={value} onChange={change} />
          {r && <output aria-live="polite" className="flex justify-between gap-2">
            <span>{r.label}</span>
            <strong className="tabular-nums">{format.format(value * r.rate + r.offset)}{r.unit}</strong>
          </output>}
        </>
      }
    }
  }
  function group(blocks: Block[], prefix: string) {
    return blocks.map((block, i) => {
      const key = prefix + '.' + i
      return <section key={key} className="grid min-w-0 gap-4" data-changed={key === changedGroup || undefined}>
        {render(block, key)}
      </section>
    })
  }
  return <article className="grid gap-4">
    <header className="flex items-start justify-between gap-2">
      <div className="min-w-0">
        <h2>{card.title}{card.hint && <Hint text={card.hint}/>}</h2>
        {card.subtitle && <p className="subtitle">{card.subtitle}</p>}
      </div>
      {card.blocks.some(b => ['switch','select','slider','tabs','table'].includes(b.type)) &&
        <Reset onClick={() => { setState({}); reset(n => n + 1) }} />}
    </header>
    {group(card.blocks, String(generation))}
  </article>
}

const root = document.getElementById('root')!
function fail() {
  root.setAttribute('role', 'alert')
  root.textContent = '无法显示交互预览，请检查组件类型和数据格式。'
}
const spec = document.getElementById('tandem-spec')!
const renderer = createRoot(root, {onUncaughtError: fail})
function renderCard() {
  try {
    const card = parseCard(spec.textContent!)
    renderer.render(<Preview card={card}/>)
  } catch { fail() }
}

// A prewarmed sandbox starts without any spec. Native code supplies it once,
// after the same file validation as a cold mount. Both use the same parser.
if (spec.hasAttribute('data-deferred')) {
  spec.addEventListener('tandem-input', renderCard, {once: true})
  spec.setAttribute('data-ready', '')
} else {
  renderCard()
}
