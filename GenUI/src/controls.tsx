import { useId, useState } from "react"
import { Radio } from "@base-ui/react/radio"
import { RadioGroup } from "@base-ui/react/radio-group"
import { Select as Menu } from "@base-ui/react/select"
import { Slider as Range } from "@base-ui/react/slider"
import { Switch as Toggle } from "@base-ui/react/switch"
import { Tooltip } from "@base-ui/react/tooltip"

// SVG paths from OpenAI Apps SDK UI (MIT).
const Check = () => (
  <svg width="1em" height="1em" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
    <path
      fillRule="evenodd"
      d="M18.063 5.674a1 1 0 0 1 .263 1.39l-7.5 11a1 1 0 0 1-1.533.143l-4.5-4.5a1 1 0 1 1 1.414-1.414l3.647 3.647 6.82-10.003a1 1 0 0 1 1.39-.263Z"
      clipRule="evenodd"
    />
  </svg>
)

const ChevronDown = () => (
  <svg width="1em" height="1em" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
    <path
      fillRule="evenodd"
      d="M4.293 8.293a1 1 0 0 1 1.414 0L12 14.586l6.293-6.293a1 1 0 1 1 1.414 1.414l-7 7a1 1 0 0 1-1.414 0l-7-7a1 1 0 0 1 0-1.414Z"
      clipRule="evenodd"
    />
  </svg>
)

const InfoCircle = () => (
  <svg width="1em" height="1em" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
    <path
      d="M13 12C13 11.4477 12.5523 11 12 11C11.4477 11 11 11.4477 11 12V16C11 16.5523 11.4477 17 12 17C12.5523 17 13 16.5523 13 16V12Z"
      fill="currentColor"
    />
    <path
      d="M12 2C6.47715 2 2 6.47715 2 12C2 17.5228 6.47715 22 12 22C17.5228 22 22 17.5228 22 12C22 6.47715 17.5228 2 12 2ZM4 12C4 7.58172 7.58172 4 12 4C16.4183 4 20 7.58172 20 12C20 16.4183 16.4183 20 12 20C7.58172 20 4 16.4183 4 12Z"
      fill="currentColor"
    />
    <path
      d="M12 9.30005C12.6351 9.30005 13.15 8.78518 13.15 8.15005C13.15 7.51492 12.6351 7.00005 12 7.00005C11.3649 7.00005 10.85 7.51492 10.85 8.15005C10.85 8.78518 11.3649 9.30005 12 9.30005Z"
      fill="currentColor"
    />
  </svg>
)

type Choice<T> = { value: T; onChange: (next: T) => void }

export function Tabs({ labels, value, onChange }: Choice<number> & { labels: string[] }) {
  return (
    <RadioGroup className="tg-tabs" aria-label="切换视图" value={value} onValueChange={onChange}>
      {labels.map((label, index) => (
        <Radio.Root key={index} className="tg-tab" value={index}>
          {label}
        </Radio.Root>
      ))}
    </RadioGroup>
  )
}

type SelectProps = Choice<string> & { label: string; options: string[] }

export function Select({ label, options, value, onChange }: SelectProps) {
  return (
    <div className="tg-row tg-select">
      <Menu.Root
        value={value}
        onValueChange={(next) => { if (next !== null) onChange(next) }}
        modal={false}
      >
        <Menu.Label>{label}</Menu.Label>
        <Menu.Trigger className="tg-trigger">
          <Menu.Value />
          <Menu.Icon className="tg-chevron"><ChevronDown /></Menu.Icon>
        </Menu.Trigger>
        <Menu.Portal>
          <Menu.Positioner className="tg-layer" alignItemWithTrigger={false} align="end" sideOffset={4} collisionPadding={6}>
            <Menu.Popup className="tg-menu">
              <Menu.List className="tg-list">
                {options.map((option) => (
                  <Menu.Item key={option} value={option} className="tg-option">
                    <Menu.ItemText>{option}</Menu.ItemText>
                    <Menu.ItemIndicator className="tg-check"><Check /></Menu.ItemIndicator>
                  </Menu.Item>
                ))}
              </Menu.List>
            </Menu.Popup>
          </Menu.Positioner>
        </Menu.Portal>
      </Menu.Root>
    </div>
  )
}

type SwitchProps = { label: string; checked: boolean; onChange: (next: boolean) => void }

export function Switch({ label, checked, onChange }: SwitchProps) {
  return (
    <label className="tg-row tg-switch">
      <span>{label}</span>
      <Toggle.Root aria-label={label} className="tg-toggle" checked={checked} onCheckedChange={onChange}>
        <Toggle.Thumb className="tg-knob" />
      </Toggle.Root>
    </label>
  )
}

type SliderProps = Choice<number> & {
  label: string
  min: number
  max: number
  step: number
  unit?: string
}

export function Slider({ label, min, max, step, value, onChange, unit = "" }: SliderProps) {
  return (
    <Range.Root
      className="tg-slider"
      min={min}
      max={max}
      step={step}
      largeStep={step * 10}
      thumbAlignment="edge-client-only"
      value={value}
      onValueChange={onChange}
    >
      <div className="tg-row">
        <Range.Label>{label}</Range.Label>
        <Range.Value className="tg-value">{(_, [n]) => `${n}${unit}`}</Range.Value>
      </div>
      <Range.Control className="tg-control">
        <Range.Track className="tg-track">
          <Range.Indicator className="tg-fill" />
          <Range.Thumb className="tg-thumb" getAriaValueText={(_, n) => `${n}${unit}`} />
        </Range.Track>
      </Range.Control>
    </Range.Root>
  )
}

export function Hint({ text }: { text: string }) {
  const [open, setOpen] = useState(false)
  const descriptionId = useId()
  return (
    <Tooltip.Root open={open} onOpenChange={setOpen}>
      <span id={descriptionId} hidden>{text}</span>
      <Tooltip.Trigger
        className="tg-hint"
        type="button"
        aria-label="说明"
        aria-describedby={descriptionId}
        delay={150}
        closeOnClick={false}
        onClick={() => setOpen(!open)}
      >
        <InfoCircle />
      </Tooltip.Trigger>
      <Tooltip.Portal>
        <Tooltip.Positioner className="tg-layer" sideOffset={4} collisionPadding={6}>
          <Tooltip.Popup role="tooltip" className="tg-tip">{text}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  )
}

export function Reset({ onClick }: { onClick: () => void }) {
  return <button type="button" className="tg-reset" onClick={onClick}>重置</button>
}
