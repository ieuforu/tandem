// The fragment runs in its own document. Keep all interactions, including state,
// inside that document. There are no dependencies on the app or a CDN.
enum WidgetStyle {
  static let prefix: String = #"""
    <style>
    :root {
      color-scheme: light dark;
      --font-size-base: 14px;
      --font-sans: -apple-system, system-ui, "PingFang SC", "Noto Sans CJK SC", sans-serif;
      --font-mono: ui-monospace, Menlo, "PingFang SC", monospace;
      --widget-press: 80ms;
      --widget-hover: 120ms;
      --widget-content: 160ms;
      --widget-enter: cubic-bezier(.19, 1, .22, 1);
      --background: #fff; --foreground: #1d1d20; --card: #fafafc; --popover: #fff;
      --muted: #efeff2; --muted-foreground: #64646b; --border: #0000001c; --input: #00000036;
      --blue: #0866ce; --green: #087d61; --orange: #b9500c;
      --purple: #7650c9; --red: #c12e44; --yellow: #997108;
      --card-foreground: var(--foreground); --popover-foreground: var(--foreground);
      --primary: var(--foreground); --primary-foreground: var(--background);
      --secondary: var(--muted); --secondary-foreground: var(--foreground);
      --ring: var(--blue); --destructive: var(--red); --accent-foreground: var(--blue);
      --accent: color-mix(in srgb, var(--blue) 12%, transparent);
      --viz-series-1: var(--blue); --viz-series-2: var(--green); --viz-series-3: var(--orange);
      --viz-series-4: var(--purple); --viz-series-5: var(--red); --viz-series-6: var(--yellow);
      font: var(--font-size-base)/1.5 var(--font-sans);
      color: var(--foreground); accent-color: var(--blue);
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --background: #1c1c1e; --foreground: #f2f2f5; --card: #252527; --popover: #424245;
        --muted: #303033; --muted-foreground: #b4b4bd; --border: #ffffff24; --input: #ffffff42;
        --blue: #6cb7ff; --green: #5bd7b1; --orange: #ffa464;
        --purple: #bc9bff; --red: #ff7b88; --yellow: #efc958;
      }
    }
    *, *::before, *::after { box-sizing: border-box }
    [hidden] { display: none !important }
    body { display: flow-root; margin: 0; overflow-wrap: anywhere }
    :where(code, pre, kbd, samp) { font-family: var(--font-mono) }
    h1, h2, h3, p { margin: 0 }
    h1, h2, h3 { font-weight: 600; line-height: 1.35 }
    h1 { font-size: 1.4rem } h2 { font-size: 1.2rem } h3 { font-size: 1rem }
    img, svg, canvas { max-width: 100% }
    hr { border: 0; border-top: 1px solid var(--border); margin: 1rem 0 }
    a { color: var(--blue); text-underline-offset: .16em }
    .text-small { font-size: 12px }
    .text-muted { color: var(--muted-foreground) }
    .text-destructive { color: var(--destructive) }
    .tabular-nums, .text-end, .viz-stat-value { font-variant-numeric: tabular-nums }
    .sr-only { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%) }
    .card { background: var(--card); color: var(--card-foreground); padding: 14px; border-radius: 14px }
    .viz-stat-value { font-size: 1.6rem; font-weight: 600 }
    .viz-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 180px), 1fr)); gap: 12px }
    .viz-row, .viz-controls, .viz-picker { display: flex; flex-wrap: wrap; align-items: center; gap: 8px }
    .viz-controls > .form-label { flex: 1 1 max(170px, 45%); min-width: 0 }
    .viz-badge { font-size: 12px; background: var(--accent); color: var(--accent-foreground); border-radius: 1em; padding: 2px 8px }
    .progress { height: 7px; background: var(--muted); border-radius: 10px; overflow: hidden }
    .progress-bar { height: 100%; background: var(--blue); border-radius: inherit }
    button, input, select, textarea { font: inherit; letter-spacing: inherit; min-width: 0; max-width: 100% }
    .btn, .nav-link, .form-control, .form-select {
      color: inherit; background: var(--background); border: 1px solid var(--input);
      border-radius: 9px; padding: 5px 10px; min-height: 32px; line-height: 1.45;
    }
    .form-label { display: grid; gap: 5px }
    .form-check { display: inline-flex; align-items: center; gap: 5px; min-height: 28px }
    .form-range { margin: 0; min-height: 24px }
    .form-control { caret-color: var(--ring) }
    .form-control, .form-select, .form-range, .btn-block, .viz-tile { width: 100% }
    .form-control-color { width: 44px; padding: 2px }
    [aria-invalid="true"] { border-color: var(--destructive) }
    .btn, .nav-link {
      display: inline-flex; align-items: center; justify-content: center; gap: 6px;
      font-weight: 500; border-color: var(--border); text-decoration: none;
      -webkit-user-select: none; user-select: none; touch-action: manipulation;
    }
    .btn-ghost, .nav-link { border-color: transparent; background: transparent; --widget-hover-base: transparent }
    .btn-primary, .btn:not(.viz-tile):is([aria-pressed=true],[aria-selected=true],.is-selected) {
      background: var(--primary); color: var(--primary-foreground);
    }
    .viz-tile:is([aria-pressed=true],[aria-selected=true],.is-selected) { box-shadow: inset 0 0 0 2px var(--ring) }
    :disabled, [aria-disabled=true] { opacity: .5 }
    .nav-pills { display: flex; width: fit-content; max-width: 100%; flex-wrap: wrap; background: var(--muted); padding: 3px; border-radius: 11px }
    .nav-justified { width: 100% } .nav-justified .nav-link { flex: 1 }
    .nav-link { font-size: 13px; color: var(--muted-foreground); min-height: 28px; padding: 3px 11px; border-radius: 8px }
    .nav-link:is(.active,[aria-selected=true]) { color: var(--popover-foreground); background: var(--popover); box-shadow: 0 1px 3px #0002 }
    /* Keep keyboard focus visible even against the iframe edge. */
    :where(.cursor-interaction, svg [role=button]):focus-visible { outline: 2px solid var(--ring); outline-offset: 2px }
    :where(.btn, .nav-link, .form-control, .form-select, .form-range):focus-visible {
      outline: 2px solid var(--ring); outline-offset: -2px;
    }
    :where(.btn:is(.btn-primary, [aria-pressed=true], [aria-selected=true], .is-selected):not(.viz-tile)):focus-visible {
      outline-color: currentColor; outline-offset: -4px;
    }
    :where(.viz-tile, .form-control[aria-invalid=true], .form-select[aria-invalid=true]):focus-visible { outline-offset: -5px }
    :is(.form-control, .form-select):focus:not([aria-invalid=true]) { border-color: var(--ring) }
    :where(.btn, .nav-link, .form-select, .form-range, .form-check-input, .cursor-interaction, svg [role=button]) {
      cursor: pointer;
    }
    :where(.btn, .nav-link, .form-select, .form-range, .form-check-input, .cursor-interaction, svg [role=button]):is(:disabled, [aria-disabled=true]) {
      cursor: not-allowed;
    }
    @media (hover: hover) {
      :where(.btn, .nav-link):where(:not(.active, .btn-primary, .viz-tile, [aria-pressed=true],
        [aria-selected=true], .is-selected, :disabled, [aria-disabled=true])):hover {
        background-color: color-mix(in srgb, var(--foreground) 6%, var(--widget-hover-base, var(--background)));
      }
      :where(.nav-link:not(.active, [aria-selected=true], :disabled, [aria-disabled=true])):hover { color: var(--foreground) }
      :where(:is(.form-control, .form-select):enabled:not(:focus, [aria-invalid=true], [aria-disabled=true])):hover {
        border-color: var(--muted-foreground);
      }
      :where(.btn-primary, .btn:is([aria-pressed=true], [aria-selected=true], .is-selected),
        .viz-tile, svg [role=button], svg .cursor-interaction):where(:not(:disabled, [aria-disabled=true])):hover { opacity: .88 }
    }
    :where(.btn, .nav-link, svg [role=button], svg .cursor-interaction):where(:not(:disabled, [aria-disabled=true])):active { opacity: .72 }
    @media (prefers-reduced-motion: no-preference) {
      :where(.btn, .nav-link, .form-control, .form-select, svg [role=button], svg .cursor-interaction) {
        transition: opacity var(--widget-hover) var(--widget-enter);
      }
      :where(.btn, .nav-link) { transition-property: opacity, box-shadow, scale, background-color, color }
      /* Switch inverse labels and fills together without fading through gray. */
      :where(.btn:is([aria-pressed], [aria-selected], .is-selected)) { transition-property: opacity, box-shadow, scale }
      :where(.form-control, .form-select) { transition-property: border-color }
      :where(.btn, .nav-link, svg [role=button], svg .cursor-interaction):where(:not(:disabled, [aria-disabled=true]):active) {
        transition-duration: var(--widget-press);
      }
      :where(.btn, .nav-link):where(:not(.viz-tile, .btn-block, :disabled, [aria-disabled=true]):active) { scale: .98 }
      :where(.progress-bar) { transition: width var(--widget-content) var(--widget-enter) }
    }
    @media (prefers-contrast: more) {
      :root { --border: var(--muted-foreground); --input: var(--muted-foreground) }
      .nav-link:is(.active,[aria-selected=true]) { border-color: currentColor }
      :where(.btn, .nav-link, .form-control, .form-select):focus-visible { outline-width: 3px; outline-offset: -5px }
    }
    .viz-dotted-background { background-image: radial-gradient(var(--border) 1px, transparent 1px); background-size: 14px 14px }
    .viz-picker { justify-content: center; margin-top: 12px; font-size: 13px }
    :where(.viz-picker) .btn { min-width: 32px; border-radius: 50%; font-size: 20px; line-height: 1; padding: 0 }
    .viz-picker select { width: auto; max-width: 60% }
    @media (pointer: coarse) {
      :is(.btn, .nav-link, .form-control, .form-select, .form-check, .form-range) { min-height: 44px; min-width: min(44px, 100%) }
      .form-control, .form-select { font-size: max(16px, 1rem) }
    }
    .table-responsive { min-width: 0; max-width: 100%; overflow-x: auto; overflow-wrap: normal }
    .table {
      width: 100%; border-collapse: collapse; text-align: start;
      font-size: 13px; line-height: 1.55; font-variant-numeric: tabular-nums;
    }
    .table :where(td, th) { text-align: inherit; padding: 9px 8px; border-bottom: 1px solid var(--border) }
    .table :where(th) { font-weight: 600 }
    .table :where(thead th) { padding-block: 7px; border-bottom-color: var(--input) }
    .table :where(td, th):where(:first-child) { padding-inline-start: 0 }
    .table :where(td, th):where(:last-child) { padding-inline-end: 0 }
    .table-sm :where(td, th) { padding-block: 5px }
    .table :where(tbody:last-child tr:last-child > :is(td, th)) { border-bottom: 0 }
    .table .text-end, .text-end { text-align: end }
    .table .text-center, .text-center { text-align: center }
    .text-nowrap { white-space: nowrap }
    </style>
    <script>
    (() => {
      window.openai = {
        widgetState: null,
        async setWidgetState({modelContent = null, privateContent = null}) {
          const json = JSON.stringify({modelContent, privateContent});
          if (new TextEncoder().encode(json).length > 16384) throw new RangeError("Widget state exceeds 16 KiB");
          this.widgetState = JSON.parse(json);
        }
      };

      const group = ".nav.nav-pills[role=tablist]";
      const items = list => [...list.querySelectorAll(".nav-link[role=tab]")].filter(t => t.closest(group) === list);
      const enabled = t => !t.matches(":disabled,[aria-disabled=true],[hidden]");
      function select(tabs, tab) {
        if (!tab) return;
        for (const t of tabs) {
          t.classList.toggle("active", t === tab);
          t.setAttribute("aria-selected", t === tab);
          t.tabIndex = t === tab ? 0 : -1;
          const panel = document.getElementById(t.getAttribute("aria-controls"));
          if (panel?.matches("[role=tabpanel]")) panel.hidden = t.getAttribute("aria-controls") !== tab.getAttribute("aria-controls");
        }
      }
      function handle(event) {
        const tab = event.target.closest(".nav-link[role=tab]");
        const list = tab?.closest(group);
        if (!list || !enabled(tab)) return;
        const tabs = items(list);
        if (event.type === "click") {
          select(tabs, tab);
          return;
        }
        const active = tabs.filter(enabled), i = active.indexOf(tab), n = active.length;
        const next = {ArrowRight:(i+1)%n, ArrowLeft:(i+n-1)%n, Home:0, End:n-1}[event.key];
        if (!active[next] || event.metaKey || event.altKey || event.ctrlKey) return;
        event.preventDefault();
        active[next].focus({preventScroll:true});
        active[next].click();
      }
      document.addEventListener("click", handle, true);
      document.addEventListener("keydown", handle);
      document.addEventListener("DOMContentLoaded", () => {
        for (const list of document.querySelectorAll(group)) {
          const tabs = items(list);
          select(tabs, tabs.find(t => enabled(t) && t.matches("[aria-selected=true]")) || tabs.find(enabled));
        }
        for (const root of document.querySelectorAll(".viz-carousel")) {
          const views = [...root.children].filter(view => view.hasAttribute("data-variant"));
          if (views.length < 2) continue;
          const picker = document.createElement("div"), menu = document.createElement("select");
          picker.className = "viz-picker";
          menu.className = "form-select";
          menu.setAttribute("aria-label", root.getAttribute("aria-label") || "选择方案");
          views.forEach((view, i) => menu.add(new Option((i+1) + "/" + views.length + " · " + view.dataset.variant)));
          function show(index) {
            menu.selectedIndex = (index + views.length) % views.length;
            views.forEach((view, i) => view.hidden = i !== menu.selectedIndex);
          }
          function step(delta, label) {
            const button = document.createElement("button");
            button.className = "btn";
            button.type = "button";
            button.textContent = delta < 0 ? "‹" : "›";
            button.setAttribute("aria-label", label);
            button.onclick = () => show(menu.selectedIndex + delta);
            return button;
          }
          menu.onchange = () => show(menu.selectedIndex);
          picker.append(step(-1, root.dataset.previousLabel || "上一项"), menu, step(1, root.dataset.nextLabel || "下一项"));
          root.append(picker);
          show(Math.max(0, views.findIndex(view => !view.hidden)));
        }
      });
    })();
    </script>
    """#
}
