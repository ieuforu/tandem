import { useLayoutEffect, useRef, useState, type PointerEvent } from "react"

interface ChartProps {
  label: string
  labels: string[]
  values: number[]
  unit?: string
  style: "bar" | "line"
}

const exact = new Intl.NumberFormat(undefined, { maximumSignificantDigits: 17 })
const tick = new Intl.NumberFormat(undefined, { notation: "compact", maximumSignificantDigits: 3 })
const height = 152
const inset = 8

// Zero stays on the scale for negative, positive and all-zero series.
function scale(values: number[]) {
  const low = Math.min(0, ...values)
  const high = Math.max(0, ...values)
  const step = Math.max(1e-300, (high - low || 1) / 4)
  const base = 10 ** Math.floor(Math.log10(step))
  const size = [1, 2, 2.5, 5, 10].find(n => base * n >= step) ?? 10
  const unit = base * size
  const bottom = Math.floor(low / unit)
  const top = Math.ceil((low === 0 && high === 0 ? 1 : high) / unit)
  const ticks = Array.from({ length: top - bottom + 1 }, (_, i) => (top - i) * unit)
  const y = (value: number) => inset + (top - value / unit) * height / (top - bottom)
  return { ticks, y }
}

// Reserve extra width for CJK characters. The readout always keeps the full label.
function axisLabel(label: string, space: number) {
  const chars = Array.from(label)
  const width = (c: string) => /[0-9a-z.,– -]/.test(c) ? 8 : 12
  let total = chars.reduce((sum, c) => sum + width(c), 0)
  if (total <= space) return { text: label, pad: total / 2 }
  while (chars.length && total + 12 > space) total -= width(chars.pop()!)
  return { text: chars.join("") + "…", pad: (total + 12) / 2 }
}

export function Chart({ label, labels, values, unit, style }: ChartProps) {
  const plot = useRef<SVGSVGElement>(null)
  const [width, setWidth] = useState(320)
  const [index, setIndex] = useState<number | null>(null)
  useLayoutEffect(() => {
    const node = plot.current!
    const update = () => setWidth(Math.max(32, node.clientWidth))
    update()
    const observer = new ResizeObserver(update)
    observer.observe(node)
    return () => observer.disconnect()
  }, [])

  const last = values.length - 1
  const active = Math.min(index ?? last, last)
  const bars = style === "bar"
  const { ticks, y } = scale(values)
  const spacing = (width - 2 * inset) / (bars || !last ? values.length : last)
  const x = (i: number) => inset + spacing * (bars || !last ? i + 0.5 : i)
  const barWidth = Math.min(48, spacing * 0.68)
  const readout = exact.format(values[active]!) + (unit ? " " + unit : "")
  const labelCount = Math.min(values.length, Math.max(1, Math.floor(width / 66) + 1))
  const labelSpace = width / labelCount - 8
  const select = (i: number) => setIndex(Math.min(last, Math.max(0, i)))
  function point(event: PointerEvent<SVGSVGElement>) {
    const bounds = event.currentTarget.getBoundingClientRect()
    const px = (event.clientX - bounds.left) * width / bounds.width
    select(Math.round((px - x(0)) / spacing))
  }

  return (
    <figure className="tg-chart">
      <figcaption>{label}</figcaption>
      <div
        className="tg-plot"
        role="slider"
        tabIndex={0}
        aria-label={label}
        aria-valuemin={1}
        aria-valuemax={values.length}
        aria-valuenow={active + 1}
        aria-valuetext={labels[active] + "，" + readout}
        onKeyDown={event => {
          switch (event.key) {
            case "Home": select(0); break
            case "End": select(last); break
            case "ArrowLeft": case "ArrowDown": select(active - 1); break
            case "ArrowRight": case "ArrowUp": select(active + 1); break
            default: return
          }
          event.preventDefault()
        }}
      >
        <div className="tg-y-axis" aria-hidden="true">
          {ticks.map((value, i) => <span key={i}>{tick.format(value)}</span>)}
        </div>
        <svg
          ref={plot}
          aria-hidden="true"
          width="100%"
          height={height + 38}
          viewBox={`0 0 ${width} ${height + 38}`}
          preserveAspectRatio="none"
          onPointerDown={point}
          onPointerMove={point}
        >
          {ticks.map((value, i) => (
            <line key={i} x1={inset} x2={width - inset} y1={y(value)} y2={y(value)}
              stroke={value === 0 ? "var(--muted)" : "var(--border)"} strokeOpacity={value === 0 ? 0.55 : 1} />
          ))}
          {bars ? values.map((value, i) => (
            <rect key={i} x={x(i) - barWidth / 2} y={Math.min(y(value), y(0))}
              width={barWidth} height={Math.abs(y(value) - y(0))}
              rx={Math.min(3, barWidth / 6)} fill="var(--chart)" opacity={i === active ? 1 : 0.53} />
          )) : (
            <>
              <line x1={x(active)} x2={x(active)} y1={inset} y2={inset + height}
                stroke="var(--muted)" strokeDasharray="3 4" />
              <polyline points={values.map((value, i) => x(i) + "," + y(value)).join(" ")}
                fill="none" stroke="var(--chart)" strokeWidth="2.5" strokeLinejoin="round" strokeLinecap="round" />
            </>
          )}
          {(!bars || values[active] === 0) && (
            <circle cx={x(active)} cy={y(values[active]!)} r={5} fill="var(--chart)" stroke="var(--bg)" strokeWidth={2} />
          )}
          {Array.from({ length: labelCount }, (_, j) => {
            const i = labelCount === 1 ? active : Math.round(j * last / (labelCount - 1))
            const { text, pad } = axisLabel(labels[i]!, labelSpace)
            return (
              <text key={i} x={Math.min(width - pad, Math.max(pad, x(i)))} y={height + 31}
                textAnchor="middle" fill="var(--muted)">{text}</text>
            )
          })}
        </svg>
      </div>
      <div className="tg-readout" aria-hidden="true">
        <span>{labels[active]}</span>
        <strong>{readout}</strong>
      </div>
    </figure>
  )
}

type Cell = number | string
const collator = new Intl.Collator(undefined, { numeric: true })

function compare(a: Cell, b: Cell) {
  return typeof a === "number" && typeof b === "number"
    ? a - b
    : collator.compare(String(a), String(b))
}

export function DataTable({ columns, rows }: { columns: string[]; rows: Cell[][] }) {
  const [sort, setSort] = useState<{ column: number; descending: boolean } | null>(null)
  const numeric = columns.map((_, i) => rows.every(row => typeof row[i] === "number"))
  const entries = rows.map((row, id) => ({ row, id }))
  if (sort && sort.column < columns.length) {
    const { column, descending } = sort
    entries.sort((a, b) => compare(a.row[column]!, b.row[column]!) * (descending ? -1 : 1))
  }

  return (
    <div className="tg-table-wrap" tabIndex={0} role="region" aria-label="数据表格">
      <table className="tg-table">
        <thead><tr>
          {columns.map((column, i) => {
            const current = sort?.column === i
            const direction = current ? (sort.descending ? "descending" : "ascending") : undefined
            const action = current ? (sort.descending ? "恢复原顺序" : "降序排列") : "升序排列"
            return (
              <th key={i} scope="col" aria-sort={direction} className={numeric[i] ? "tg-num" : undefined}>
                <button type="button" aria-label={column + "，" + action} title={action}
                  onClick={() => setSort(current && sort.descending ? null : { column: i, descending: current })}>
                  <span>{column}</span>
                  <svg aria-hidden="true" width="12" height="16" viewBox="0 0 12 16"
                    fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round">
                    {direction !== "descending" && <path d="M3 6l3-3 3 3" />}
                    {direction !== "ascending" && <path d="M3 10l3 3 3-3" />}
                  </svg>
                </button>
              </th>
            )
          })}
        </tr></thead>
        <tbody>
          {entries.map(({ row, id }) => (
            <tr key={id}>
              {row.map((value, i) => <td key={i} className={numeric[i] ? "tg-num" : undefined}>{value}</td>)}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  )
}

type Metric = { label: string; value: string; note?: string }

export function Metrics({ items }: { items: Metric[] }) {
  return (
    <dl className="tg-metrics">
      {items.map(({ label, value, note }, i) => (
        <div key={i}>
          <dt>{label}</dt>
          <dd>{value}</dd>
          {note && <dd className="tg-note">{note}</dd>}
        </div>
      ))}
    </dl>
  )
}
