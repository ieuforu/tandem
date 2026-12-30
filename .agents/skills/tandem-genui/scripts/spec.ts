// Shared by the offline authoring CLI and the WebKit renderer. No DOM or Node APIs.
type Item = {label: string, value: string, note?: string}
type Choice = {label: string, blocks: Block[]}
export type Block =
  | {type: 'text', text: string}
  | {type: 'metrics', items: Item[]}
  | {type: 'table', columns: string[], rows: (string | number)[][]}
  | {type: 'chart', style: 'bar' | 'line', label: string, unit?: string, labels: string[], values: number[]}
  | {type: 'tabs' | 'select', label: string, options: Choice[]}
  | {type: 'switch', label: string, value: boolean, blocks: Block[]}
  | {type: 'slider', label: string, min: number, max: number, step: number, value: number, unit?: string,
      result?: {label: string, rate: number, offset: number, unit?: string}}
export type Card = {title: string, subtitle?: string, hint?: string, blocks: Block[]}

function check(ok: unknown, context: string): asserts ok {
  if (!ok) throw new Error(context)
}
function object(value: unknown): Record<string, unknown> {
  check(value && typeof value === 'object' && !Array.isArray(value), '需要对象')
  return value as Record<string, unknown>
}
function list(value: unknown, max: number) {
  check(Array.isArray(value) && value.length && value.length <= max, '数组长度应为 1 至 ' + max)
  return value as unknown[]
}
function text(value: unknown, limit = 80) {
  check(typeof value === 'string' && value.trim() && value.length <= limit, '需要非空文本，最长 ' + limit)
  return value
}
function optional(value: unknown, limit: number) {
  return value === undefined ? undefined : text(value, limit)
}
function number(value: unknown) {
  check(typeof value === 'number' && Math.abs(value) <= 1e12, '数值应在 ±10¹² 以内')
  return value
}

export function parseCard(source: string): Card {
  check(new TextEncoder().encode(source).length <= 131072, '数据超过 128 KiB')
  const card = object(JSON.parse(source))
  let count = 0, cells = 0
  function blocks(input: unknown, depth = 1): Block[] {
    check(depth <= 5, '最多嵌套 5 层')
    return list(input, 40).map((entry): Block => {
      check(++count <= 40, '最多 40 个组件')
      const b = object(entry)
      const type = b.type
      switch (type) {
        case 'text': return {type, text: text(b.text, 500)}
        case 'metrics':
          return {type, items: list(b.items, 6).map(value => {
            const item = object(value)
            return {label: text(item.label), value: text(item.value), note: optional(item.note, 120)}
          })}
        case 'table': {
          const columns = list(b.columns, 10).map(v => text(v))
          const rows = list(b.rows, 100).map(row => {
            const fields = list(row, columns.length)
            check(fields.length === columns.length, '表格列数不匹配')
            cells += fields.length
            check(cells <= 2000, '表格总计最多 2000 格')
            return fields.map(v => typeof v === 'number' ? number(v) : text(v, 200))
          })
          return {type, columns, rows}
        }
        case 'chart': {
          check(b.style === 'bar' || b.style === 'line', '图表需要 bar 或 line')
          const labels = list(b.labels, 100).map(v => text(v))
          const values = list(b.values, 100).map(number)
          check(labels.length === values.length, '图表标签和数据的数量不一致')
          return {type, style: b.style, label: text(b.label), labels, values, unit: optional(b.unit, 16)}
        }
        case 'select':
        case 'tabs': {
          const options = list(b.options, type === 'tabs' ? 5 : 12).map(v => {
            const option = object(v)
            return {label: text(option.label, 32), blocks: blocks(option.blocks, depth + 1)}
          })
          check(options.length > 1 && new Set(options.map(o => o.label)).size === options.length,
            '需要至少两个选项且名称唯一')
          return {type, label: type === 'tabs' ? '切换视图' : text(b.label), options}
        }
        case 'switch':
          check(typeof b.value === 'boolean', '开关初值应为布尔值')
          return {type, label: text(b.label), value: b.value, blocks: blocks(b.blocks, depth + 1)}
        case 'slider': {
          const min = number(b.min), max = number(b.max), step = number(b.step), value = number(b.value)
          const aligned = (n: number) => Math.abs(n - Math.round(n)) < 1e-6
          check(min < max && step >= 0.0001 && step <= max - min && min <= value && value <= max &&
            (max - min) / step <= 10000 && aligned((max - min) / step) && aligned((value - min) / step),
            '请检查滑块范围、步长与初值')
          const r = b.result === undefined ? undefined : object(b.result)
          return {type, label: text(b.label), min, max, step, value, unit: optional(b.unit, 16),
            result: r && {label: text(r.label), rate: number(r.rate),
              offset: r.offset === undefined ? 0 : number(r.offset), unit: optional(r.unit, 16)}}
        }
        default: throw new Error('未知组件类型')
      }
    })
  }
  return {title: text(card.title), subtitle: optional(card.subtitle, 200),
    hint: optional(card.hint, 240), blocks: blocks(card.blocks)}
}
