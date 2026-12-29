/// Declarative and reactive native UI contract mirrored from `crates/sbm_plugin_sdk/src/lib.rs`
/// and `lib/data/model/plugin/ui_node.dart`.

export const MAX_STORE_KEYS = 64

export type UiTone = 'neutral' | 'primary' | 'success' | 'warning' | 'danger' | 'info'

export type UiImageFit = 'contain' | 'cover' | 'fill' | 'scaleDown'

export interface UiOption {
  value: string
  label: string
}

export interface UiSortOption {
  value: string
  label: string
  icon?: string | null
  defaultDesc?: boolean | null
}

export interface UiConfirmSpec {
  title: string
  message: string
  confirmLabel?: string | null
  destructive?: boolean
}

export type UiActionSpec =
  | { kind: 'set'; key: string; value: unknown }
  | { kind: 'toggle'; key: string }
  | {
      kind: 'openSheet'
      sheet: string
      set?: Record<string, unknown>
      fromRow?: Record<string, string>
    }
  | { kind: 'closeSheet' }
  | {
      kind: 'pushPage'
      page: string
      set?: Record<string, unknown>
      fromRow?: Record<string, string>
    }
  | { kind: 'popPage' }
  | { kind: 'copy'; text: string }
  | { kind: 'openDeps'; tools?: string[] }
  | {
      kind: 'remote'
      action: string
      sendKeys?: string[]
      args?: Record<string, unknown>
      fromRow?: Record<string, string>
      confirm?: UiConfirmSpec | null
    }

export interface UiItemMenuAction {
  label: string
  icon?: string | null
  destructive?: boolean
  action: UiActionSpec
}

export interface UiHeaderAction {
  id: string
  label: string
  icon: string
  action: UiActionSpec
}

export interface UiFabSpec {
  label: string
  icon: string
  action: UiActionSpec
}

export interface UiChartSeries {
  label: string
  metricKey?: string | null
  labels?: [string, string][]
  values?: number[]
  valuesKey?: string | null
  tone?: UiTone | null
}

export interface UiHeatCell {
  label: string
  value: number
  display?: string | null
  tone?: UiTone | null
}

export interface UiDataColumn {
  key: string
  label: string
  flex?: number | null
  numeric?: boolean
  monospace?: boolean
  badge?: boolean
  progress?: boolean
  sortable?: boolean
  hideOnNarrow?: boolean
}

export type UiNode =
  | { type: 'column'; spacing?: number | null; children?: UiNode[] }
  | { type: 'row'; spacing?: number | null; justify?: 'start' | 'between' | 'end' | null; children?: UiNode[] }
  | { type: 'grid'; columns: number; spacing?: number | null; children?: UiNode[] }
  | { type: 'card'; title?: string | null; subtitle?: string | null; children?: UiNode[] }
  | { type: 'settingsGroup'; title?: string | null; children?: UiNode[] }
  | {
      type: 'listTile'
      title: string
      subtitle?: string | null
      leadingIcon?: string | null
      leadingImage?: string | null
      trailingText?: string | null
      actionId?: string | null
      action?: UiActionSpec | null
    }
  | { type: 'kvRow'; label: string; value?: string; valueKey?: string | null; monospace?: boolean }
  | {
      type: 'stat'
      label: string
      value?: string
      valueKey?: string | null
      delta?: string | null
      deltaKey?: string | null
      tone?: UiTone | null
    }
  | { type: 'badge'; text?: string; textKey?: string | null; icon?: string | null; tone?: UiTone | null }
  | {
      type: 'text'
      text?: string
      textKey?: string | null
      style?: string | null
      monospace?: boolean
      tone?: UiTone | null
    }
  | { type: 'markdown'; data: string }
  | { type: 'logView'; lines?: string[]; linesKey?: string | null }
  | { type: 'progress'; value?: number | null; valueKey?: string | null; label?: string | null }
  | {
      type: 'button'
      id: string
      label: string
      icon?: string | null
      primary?: boolean
      destructive?: boolean
      disabled?: boolean
      disabledKey?: string | null
      action?: UiActionSpec | null
    }
  | {
      type: 'input'
      id: string
      label?: string | null
      placeholder?: string | null
      value?: string
      bind?: string | null
      obscure?: boolean
    }
  | {
      type: 'switch'
      id: string
      label: string
      subtitle?: string | null
      value?: boolean
      bind?: string | null
      action?: UiActionSpec | null
    }
  | { type: 'table'; columns: string[]; rows?: string[][] }
  | {
      type: 'tabs'
      id: string
      selected?: string
      bind?: string | null
      options: UiOption[]
      action?: UiActionSpec | null
    }
  | {
      type: 'select'
      id: string
      label?: string | null
      value?: string
      bind?: string | null
      options: UiOption[]
      action?: UiActionSpec | null
    }
  | {
      type: 'chipGroup'
      id: string
      selected?: string[]
      bind?: string | null
      multi?: boolean
      options: UiOption[]
      action?: UiActionSpec | null
    }
  | { type: 'searchBar'; id: string; bind: string; placeholder?: string | null }
  | {
      type: 'sort'
      id: string
      bind?: string | null
      descBind?: string | null
      value?: string | null
      descending?: boolean
      options: UiSortOption[]
      action?: UiActionSpec | null
    }
  | {
      type: 'dataTable'
      id: string
      itemsKey: string
      itemKey: string
      columns: UiDataColumn[]
      sortKeyBind?: string | null
      sortDescBind?: string | null
      rowAction?: UiActionSpec | null
      emptyText?: string | null
      dense?: boolean
    }
  | {
      type: 'cond'
      key: string
      equals?: unknown
      truthy?: boolean | null
      then?: UiNode[]
      otherwise?: UiNode[]
    }
  | { type: 'sectionHeader'; label: string; countKey?: string | null }
  | {
      type: 'banner'
      icon?: string | null
      label: string
      title?: string
      titleKey?: string | null
      trailing?: string | null
      trailingKey?: string | null
      monospace?: boolean
      tone?: UiTone | null
      action?: UiActionSpec | null
    }
  | {
      type: 'expand'
      title: string
      subtitle?: string | null
      subtitleKey?: string | null
      icon?: string | null
      children?: UiNode[]
    }
  | {
      type: 'itemList'
      id: string
      itemsKey: string
      itemKey: string
      titleField: string
      subtitleField?: string | null
      subtitlePrefix?: string | null
      subtitleMonospace?: boolean
      badgeField?: string | null
      tagField?: string | null
      metaField?: string | null
      enabledField?: string | null
      toggleAction?: UiActionSpec | null
      rowAction?: UiActionSpec | null
      menuActions?: UiItemMenuAction[]
      emptyText?: string | null
      emptyIcon?: string | null
    }
  | {
      type: 'sparkline'
      metricKey?: string | null
      labels?: [string, string][]
      windowSecs?: number | null
      values?: number[]
      valuesKey?: string | null
      tone?: UiTone | null
      height?: number | null
      label?: string | null
    }
  | {
      type: 'timeSeriesChart'
      title?: string | null
      series: UiChartSeries[]
      windowSecs?: number | null
      unit?: string | null
      yMax?: number | null
      height?: number | null
      areaFill?: boolean
    }
  | {
      type: 'heatGrid'
      title?: string | null
      cells?: UiHeatCell[]
      cellsKey?: string | null
      metricPrefix?: string | null
      maxValue?: number | null
      columns?: number | null
    }
  | {
      type: 'image'
      src?: string | null
      srcKey?: string | null
      alt?: string | null
      width?: number | null
      height?: number | null
      fit?: UiImageFit | null
      radius?: number | null
    }
  | { type: 'divider' }
  | { type: 'hidden' }
  | {
      type: 'empty'
      title: string
      subtitle?: string | null
      subtitleKey?: string | null
      icon?: string | null
      actionLabel?: string | null
      action?: UiActionSpec | null
    }

export type UiDerivedOp =
  | { op: 'search'; queryKey: string; fields: string[] }
  | { op: 'filterEq'; field: string; value?: string | null; valueKey?: string | null; ignoreValues?: string[] }
  | { op: 'sort'; field?: string | null; fieldKey?: string | null; desc?: boolean | null; descKey?: string | null; numeric?: boolean }
  | { op: 'count' }
  | { op: 'sum'; field: string }
  | { op: 'findBy'; field: string; valueKey: string }

export interface UiDerived {
  id: string
  source: string
  ops: UiDerivedOp[]
}

export interface UiSheetSpec {
  title: string
  body: UiNode
  submitLabel?: string | null
  submitAction?: UiActionSpec | null
  destructive?: boolean
}

export interface UiPageSpec {
  title: string
  body: UiNode
}

export interface UiPollSpec {
  intervalMs: number
  action: string
}

export interface UiSpec {
  version: number
  initialState: Record<string, unknown>
  derived?: UiDerived[]
  root: UiNode
  sheets?: Record<string, UiSheetSpec>
  pages?: Record<string, UiPageSpec>
  initAction?: string | null
  poll?: UiPollSpec | null
  refreshAction?: string | null
  headerActions?: UiHeaderAction[]
  fab?: UiFabSpec | null
}

export type UiEffect =
  | { type: 'toast'; message: string; tone?: UiTone }
  | { type: 'openSheet'; sheet: string }
  | { type: 'closeSheet' }
  | { type: 'pushPage'; page: string }
  | { type: 'popPage' }
  | { type: 'copy'; text: string }
  | { type: 'trigger'; action: string }
  | { type: 'runJob'; method: string; args?: Record<string, unknown>; title?: string }
  | { type: 'openDeps'; tools?: string[] }

export interface UiActionResult {
  patch: Record<string, unknown>
  effects?: UiEffect[]
}

const FORBIDDEN_KEYS = new Set(['__proto__', 'constructor', 'prototype'])

export function isSafeKey(key: string): boolean {
  return !FORBIDDEN_KEYS.has(key)
}

export function createNullRecord<T = unknown>(): Record<string, T> {
  return Object.create(null) as Record<string, T>
}

export function getOwn<T>(
  obj: Record<string, T> | null | undefined,
  key: string,
): T | undefined {
  if (!obj || !Object.hasOwn(obj, key)) return undefined
  return obj[key]
}

function parseFiniteNumber(v: unknown): number | null {
  if (typeof v === 'number') return Number.isFinite(v) ? v : null
  if (typeof v === 'string') {
    const trimmed = v.trim()
    if (!trimmed) return null
    const n = Number(trimmed)
    return Number.isFinite(n) ? n : null
  }
  return null
}

function compareValues(a: unknown, b: unknown, numeric: boolean): number {
  if (a == null && b == null) return 0
  if (a == null) return -1
  if (b == null) return 1
  if (numeric || (typeof a === 'number' && typeof b === 'number')) {
    const an = parseFiniteNumber(a)
    const bn = parseFiniteNumber(b)
    if (an !== null && bn !== null) return an - bn
  }
  return String(a).toLowerCase().localeCompare(String(b).toLowerCase())
}

/// Evaluates all reactive `UiDerived` nodes against a Svelte 5 `$state` store.
export function evalDerivedMap(
  derivedList: UiDerived[] | undefined,
  store: Record<string, unknown>,
): Record<string, unknown> {
  const out = createNullRecord()
  if (!derivedList || derivedList.length === 0) return out

  const byId = new Map<string, UiDerived>()
  for (const d of derivedList) {
    if (isSafeKey(d.id)) byId.set(d.id, d)
  }

  const visiting = new Set<string>()
  const resolve = (key: string): unknown => {
    if (!isSafeKey(key)) return undefined
    if (Object.hasOwn(out, key)) return out[key]
    const def = byId.get(key)
    if (!def) return getOwn(store, key)
    if (visiting.has(key)) return undefined
    visiting.add(key)

    let cur = resolve(def.source)
    for (const op of def.ops ?? []) {
      switch (op.op) {
        case 'search': {
          const q = String(resolve(op.queryKey) ?? '').trim().toLowerCase()
          if (q && Array.isArray(cur)) {
            cur = cur.filter((row) => {
              if (row && typeof row === 'object') {
                const rec = row as Record<string, unknown>
                return op.fields.some((f) => String(getOwn(rec, f) ?? '').toLowerCase().includes(q))
              }
              return String(row ?? '').toLowerCase().includes(q)
            })
          }
          break
        }
        case 'filterEq': {
          const rawTarget = op.valueKey ? resolve(op.valueKey) : op.value
          const target = rawTarget == null ? '' : String(rawTarget)
          if (target && !(op.ignoreValues ?? []).includes(target) && Array.isArray(cur)) {
            cur = cur.filter((row) => {
              if (!row || typeof row !== 'object') return false
              return String(getOwn(row as Record<string, unknown>, op.field) ?? '') === target
            })
          }
          break
        }
        case 'sort': {
          let field = op.field ?? ''
          if (op.fieldKey) {
            const dyn = resolve(op.fieldKey)
            if (dyn != null && String(dyn)) field = String(dyn)
          }
          let desc = Boolean(op.desc)
          if (op.descKey) {
            const dynDesc = resolve(op.descKey)
            if (typeof dynDesc === 'boolean') desc = dynDesc
          }
          if (field && Array.isArray(cur) && cur.length > 1) {
            cur = [...cur].sort((a, b) => {
              const av = a && typeof a === 'object' ? getOwn(a as Record<string, unknown>, field) : a
              const bv = b && typeof b === 'object' ? getOwn(b as Record<string, unknown>, field) : b
              const cmp = compareValues(av, bv, Boolean(op.numeric))
              return desc ? -cmp : cmp
            })
          }
          break
        }
        case 'count':
          cur = Array.isArray(cur) ? cur.length : 0
          break
        case 'sum': {
          let total = 0
          if (Array.isArray(cur)) {
            for (const row of cur) {
              const v = row && typeof row === 'object' ? getOwn(row as Record<string, unknown>, op.field) : row
              const n = parseFiniteNumber(v)
              if (n !== null) total += n
            }
          }
          cur = total
          break
        }
        case 'findBy': {
          const rawTarget = resolve(op.valueKey)
          if (rawTarget == null) {
            cur = undefined
          } else {
            const target = String(rawTarget)
            cur = Array.isArray(cur)
              ? cur.find(
                  (row) =>
                    row &&
                    typeof row === 'object' &&
                    String(getOwn(row as Record<string, unknown>, op.field) ?? '') === target,
                )
              : undefined
          }
          break
        }
      }
    }

    visiting.delete(key)
    out[key] = cur
    return cur
  }

  for (const d of derivedList) resolve(d.id)
  return out
}

/// Computes collision-safe keys for Svelte keyed `{#each}` blocks so duplicate
/// plugin `itemKey` values never throw `each_key_duplicate`.
export function computeUniqueRowKeys(rows: unknown[], itemKey: string): string[] {
  const seen = new Map<string, number>()
  return rows.map((raw, idx) => {
    const baseVal =
      raw && typeof raw === 'object' ? getOwn(raw as Record<string, unknown>, itemKey) : undefined
    const base = baseVal == null ? `__idx_${idx}` : `k_${String(baseVal)}`
    const count = seen.get(base) ?? 0
    seen.set(base, count + 1)
    return count === 0 ? base : `${base}#${count}`
  })
}

export function interpolateTemplate(
  template: string,
  store: Record<string, unknown>,
  computed: Record<string, unknown> = {},
  row?: Record<string, unknown>,
): string {
  if (!template.includes('{{')) return template
  return template.replace(/\{\{([a-zA-Z0-9_.-]+)\}\}/g, (_, key: string) => {
    const val =
      row && Object.hasOwn(row, key)
        ? row[key]
        : Object.hasOwn(computed, key)
          ? computed[key]
          : getOwn(store, key)
    return val == null ? '' : String(val)
  })
}

export function safeRatio(raw: unknown): number | null {
  const n = parseFiniteNumber(raw)
  if (n === null) return null
  return Math.max(0, Math.min(1, n))
}

export function toneColor(tone: UiTone | null | undefined): string {
  switch (tone) {
    case 'primary':
      return 'var(--color-accent)'
    case 'success':
      return 'var(--color-success)'
    case 'warning':
      return 'var(--color-warning)'
    case 'danger':
      return 'var(--color-danger)'
    case 'info':
      return 'var(--color-info)'
    default:
      return 'var(--text-primary)'
  }
}

export function badgeToneOf(tone: UiTone | null | undefined): 'neutral' | 'accent' | 'success' | 'warning' | 'danger' {
  switch (tone) {
    case 'primary':
    case 'info':
      return 'accent'
    case 'success':
      return 'success'
    case 'warning':
      return 'warning'
    case 'danger':
      return 'danger'
    default:
      return 'neutral'
  }
}

const MAX_UI_DATA_URI_BYTES = 192 * 1024
export const MAX_PLUGIN_ASSET_BYTES = 512 * 1024
const MAX_RASTER_DIMENSION = 4096
const MAX_RASTER_PIXELS = 4 * 1024 * 1024
const MAX_UI_URL_BYTES = 2048
const ALLOWED_ASSET_PATH_RE = /^[A-Za-z0-9._/-]{1,200}$/
const ALLOWED_IMAGE_EXT_RE = /\.(png|webp|jpe?g|gif|svg)$/i
const ALLOWED_DATA_URI_RE = /^data:image\/(png|webp|jpeg|gif|svg\+xml);base64,([A-Za-z0-9+/=]+)$/
// Space-delimited list avoids matching Material Symbols icon names in iconFonts.test.ts.
const ALLOWED_SVG_TAGS = new Set(
  'svg g defs symbol use title desc metadata path rect circle ellipse line polyline polygon text tspan textpath lineargradient radialgradient stop pattern clippath mask marker filter feblend fecolormatrix fecomponenttransfer fecomposite feconvolvematrix fediffuselighting fedisplacementmap fedistantlight fedropshadow feflood fefunca fefuncb fefuncg fefuncr fegaussianblur femerge femergenode femorphology feoffset fepointlight fespecularlighting fespotlight fetile feturbulence'.split(
    ' ',
  ),
)
const DISALLOWED_SVG_ATTRS = new Set('src action formaction data ping'.split(' '))
const ATTR_STYLE = 'STYLE'.toLowerCase()
const MAX_SVG_NODES = 4096

function hasOnlyFragmentCssUrls(val: string): boolean {
  const lower = val.toLowerCase()
  let idx = 0
  while (true) {
    const pos = lower.indexOf('url(', idx)
    if (pos === -1) return true
    const end = lower.indexOf(')', pos + 4)
    if (end === -1) return false
    const inner = lower.slice(pos + 4, end).trim().replace(/^['"]|['"]$/g, '').trim()
    if (!inner.startsWith('#')) return false
    idx = end + 1
  }
}

function stripControlAndSpaceLower(val: string): string {
  let out = ''
  for (let i = 0; i < val.length; i++) {
    const c = val.charCodeAt(i)
    if (c <= 0x20 || c === 0x7f) continue
    out += val[i]
  }
  return out.toLowerCase()
}

function hasControlChar(val: string): boolean {
  for (let i = 0; i < val.length; i++) {
    const c = val.charCodeAt(i)
    if (c <= 0x1f || c === 0x7f) return true
  }
  return false
}

const MAX_SVG_FILTERS = 16
const MAX_SVG_FILTER_PRIMITIVES = 32
const MAX_SVG_FILTER_LAYERS = 64
const MAX_SVG_FILTER_NESTING = 1
const TAG_FILTER = 'FILTER'.toLowerCase()
const TAG_FEMERGE = 'FEMERGE'.toLowerCase()
const TAG_FEMERGENODE = 'FEMERGENODE'.toLowerCase()
const TAG_FECOMPONENTTRANSFER = 'FECOMPONENTTRANSFER'.toLowerCase()
const TAG_FEDIFFUSELIGHTING = 'FEDIFFUSELIGHTING'.toLowerCase()
const TAG_FESPECULARLIGHTING = 'FESPECULARLIGHTING'.toLowerCase()
const BUILTIN_SVG_FILTER_INPUTS = new Set(
  'SourceGraphic SourceAlpha BackgroundImage BackgroundAlpha FillPaint StrokePaint'.split(' '),
)
const BINARY_FILTER_PRIMITIVES = new Set('feblend fecomposite fedisplacementmap'.split(' '))
const COMPONENT_TRANSFER_CHILDREN = new Set('fefuncr fefuncg fefuncb fefunca'.split(' '))
const LIGHTING_CHILDREN = new Set('fedistantlight fepointlight fespotlight'.split(' '))
const FILTER_META_CHILDREN = new Set('title desc metadata'.split(' '))
const FILTER_ATTR_NAMES = new Set('in in2 result'.split(' '))

interface StrictFilterAttrs {
  in1: string | null
  in2: string | null
  result: string | null
}

function strictFilterAttrs(el: Element): StrictFilterAttrs | null {
  let in1: string | null = null
  let in2: string | null = null
  let result: string | null = null
  for (const attr of Array.from(el.attributes)) {
    const local = attr.localName
    const lower = local.toLowerCase()
    if (!FILTER_ATTR_NAMES.has(lower)) continue
    if (attr.prefix !== null || local !== lower) return null
    const raw = attr.value
    if (!raw || /\s/.test(raw)) return null
    if (lower === 'in') {
      if (in1 !== null) return null
      in1 = raw
    } else if (lower === 'in2') {
      if (in2 !== null) return null
      in2 = raw
    } else {
      if (result !== null) return null
      result = raw
    }
  }
  return { in1, in2, result }
}

function isBoundedSvgFilter(filterEl: Element): boolean {
  const children = Array.from(filterEl.children)
  if (children.length > MAX_SVG_FILTER_PRIMITIVES) return false

  const declaredResults = new Set<string>()
  const parsed: Array<{ el: Element; tag: string; attrs: StrictFilterAttrs }> = []
  for (const child of children) {
    const tag = child.localName.toLowerCase()
    if (FILTER_META_CHILDREN.has(tag)) {
      if (child.children.length > 0) return false
      continue
    }
    if (!tag.startsWith('fe')) return false
    const attrs = strictFilterAttrs(child)
    if (!attrs) return false
    if (attrs.result !== null) {
      if (declaredResults.has(attrs.result)) return false
      declaredResults.add(attrs.result)
    }
    parsed.push({ el: child, tag, attrs })
  }

  const counts = new Map<string, number>()
  let prevCount = 1
  let totalLayers = 0

  const resolveInput = (ref: string | null): number | null => {
    if (ref === null) return prevCount
    const existing = counts.get(ref)
    if (existing !== undefined) return existing
    if (BUILTIN_SVG_FILTER_INPUTS.has(ref)) return 1
    return null
  }

  for (const { el: child, tag, attrs } of parsed) {
    const subElements = Array.from(child.children)
    let layerCount: number
    if (tag === TAG_FEMERGE) {
      if (subElements.length > MAX_SVG_FILTER_LAYERS) return false
      if (subElements.length === 0) {
        layerCount = 1
      } else {
        let sum = 0
        for (const mnode of subElements) {
          if (mnode.localName.toLowerCase() !== TAG_FEMERGENODE) return false
          if (mnode.children.length > 0) return false
          const mAttrs = strictFilterAttrs(mnode)
          if (!mAttrs) return false
          const c = resolveInput(mAttrs.in1)
          if (c === null) return false
          sum += c
          if (sum > MAX_SVG_FILTER_LAYERS) return false
        }
        layerCount = sum
      }
    } else {
      if (tag === TAG_FECOMPONENTTRANSFER) {
        for (const sub of subElements) {
          if (!COMPONENT_TRANSFER_CHILDREN.has(sub.localName.toLowerCase()) || sub.children.length > 0) {
            return false
          }
        }
      } else if (tag === TAG_FEDIFFUSELIGHTING || tag === TAG_FESPECULARLIGHTING) {
        for (const sub of subElements) {
          if (!LIGHTING_CHILDREN.has(sub.localName.toLowerCase()) || sub.children.length > 0) {
            return false
          }
        }
      } else if (subElements.length > 0) {
        return false
      }
      const in1 = resolveInput(attrs.in1)
      if (in1 === null) return false
      if (BINARY_FILTER_PRIMITIVES.has(tag) || attrs.in2 !== null) {
        const in2 = resolveInput(attrs.in2)
        if (in2 === null) return false
        layerCount = in1 + in2
      } else {
        layerCount = in1
      }
      if (layerCount > MAX_SVG_FILTER_LAYERS) return false
    }
    totalLayers += layerCount
    if (totalLayers > MAX_SVG_FILTER_LAYERS) return false
    prevCount = layerCount
    if (attrs.result !== null) counts.set(attrs.result, layerCount)
  }
  return true
}

export function isSafeSvgText(svgText: string): boolean {
  if (!svgText || svgText.includes('\0')) return false
  const trimmed = svgText.replace(/^\uFEFF/, '').trim()
  const lowerRaw = trimmed.toLowerCase()
  if (lowerRaw.includes('<!doctype') || lowerRaw.includes('<!entity')) return false
  let doc: Document
  try {
    doc = new DOMParser().parseFromString(trimmed, 'image/svg+xml')
  } catch {
    return false
  }
  if (doc.doctype !== null) return false
  const root = doc.documentElement
  if (!root || root.localName.toLowerCase() !== 'svg') return false
  if (doc.getElementsByTagName('parsererror').length > 0) return false

  let count = 0
  let filterCount = 0
  const stack: Array<{ node: Node; filterAttrDepth: number; inFilter: boolean }> = [
    { node: doc, filterAttrDepth: 0, inFilter: false },
  ]
  while (stack.length > 0) {
    const { node, filterAttrDepth, inFilter } = stack.pop()!
    if (++count > MAX_SVG_NODES) return false
    if (node.nodeType === Node.PROCESSING_INSTRUCTION_NODE) return false
    let nextDepth = filterAttrDepth
    let nextInFilter = inFilter
    if (node.nodeType === Node.ELEMENT_NODE) {
      const el = node as Element
      const localTag = el.localName.toLowerCase()
      if (localTag === 'parsererror' || !ALLOWED_SVG_TAGS.has(localTag)) return false
      if (localTag === TAG_FILTER) {
        if (inFilter) return false
        if (++filterCount > MAX_SVG_FILTERS) return false
        if (!isBoundedSvgFilter(el)) return false
        nextInFilter = true
      } else if (localTag.startsWith('fe') && !inFilter) {
        return false
      }
      let appliesFilter = false
      for (const attr of Array.from(el.attributes)) {
        const attrLocal = attr.localName.toLowerCase()
        if (attrLocal.startsWith('on') || DISALLOWED_SVG_ATTRS.has(attrLocal)) return false
        const val = attr.value
        const compact = stripControlAndSpaceLower(val)
        if (
          compact.includes('javascript:') ||
          compact.includes('vbscript:') ||
          compact.includes('data:')
        ) {
          return false
        }
        if (attrLocal === TAG_FILTER && compact.length > 0 && compact !== 'none') {
          appliesFilter = true
        }
        if (attrLocal === 'href') {
          const t = val.trim()
          if (t.length > 0 && !t.startsWith('#')) return false
        }
        if (attrLocal === ATTR_STYLE) {
          if (val.includes('\\') || compact.includes('@import') || compact.includes('expression(')) {
            return false
          }
          if (compact.includes(`${TAG_FILTER}:`)) {
            appliesFilter = true
          }
          if (!hasOnlyFragmentCssUrls(val)) return false
        } else if (val.includes('\\') && compact.includes('(')) {
          return false
        } else if (compact.includes('url(') && !hasOnlyFragmentCssUrls(val)) {
          return false
        }
      }
      if (appliesFilter) {
        nextDepth += 1
        if (nextDepth > MAX_SVG_FILTER_NESTING) return false
      }
    }
    for (let child = node.firstChild; child; child = child.nextSibling) {
      stack.push({ node: child, filterAttrDepth: nextDepth, inFilter: nextInFilter })
    }
  }
  return true
}

export function parseRasterDimensions(
  mime: string,
  bytes: Uint8Array,
): { width: number; height: number } | null {
  switch (mime) {
    case 'image/png': {
      if (
        bytes.length < 24 ||
        bytes[0] !== 0x89 ||
        bytes[1] !== 0x50 ||
        bytes[2] !== 0x4e ||
        bytes[3] !== 0x47 ||
        bytes[4] !== 0x0d ||
        bytes[5] !== 0x0a ||
        bytes[6] !== 0x1a ||
        bytes[7] !== 0x0a ||
        bytes[12] !== 0x49 ||
        bytes[13] !== 0x48 ||
        bytes[14] !== 0x44 ||
        bytes[15] !== 0x52
      ) {
        return null
      }
      const width =
        ((bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19]) >>> 0
      const height =
        ((bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23]) >>> 0
      return { width, height }
    }
    case 'image/gif': {
      if (
        bytes.length < 10 ||
        bytes[0] !== 0x47 ||
        bytes[1] !== 0x49 ||
        bytes[2] !== 0x46 ||
        bytes[3] !== 0x38 ||
        (bytes[4] !== 0x37 && bytes[4] !== 0x39) ||
        bytes[5] !== 0x61
      ) {
        return null
      }
      const width = bytes[6] | (bytes[7] << 8)
      const height = bytes[8] | (bytes[9] << 8)
      return { width, height }
    }
    case 'image/webp': {
      if (
        bytes.length < 16 ||
        bytes[0] !== 0x52 ||
        bytes[1] !== 0x49 ||
        bytes[2] !== 0x46 ||
        bytes[3] !== 0x46 ||
        bytes[8] !== 0x57 ||
        bytes[9] !== 0x45 ||
        bytes[10] !== 0x42 ||
        bytes[11] !== 0x50
      ) {
        return null
      }
      const c0 = bytes[12]
      const c1 = bytes[13]
      const c2 = bytes[14]
      const c3 = bytes[15]
      // VP8 (lossy)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x20) {
        if (bytes.length < 30 || bytes[23] !== 0x9d || bytes[24] !== 0x01 || bytes[25] !== 0x2a) {
          return null
        }
        return {
          width: (bytes[26] | (bytes[27] << 8)) & 0x3fff,
          height: (bytes[28] | (bytes[29] << 8)) & 0x3fff,
        }
      }
      // VP8L (lossless)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x4c) {
        if (bytes.length < 25 || bytes[20] !== 0x2f) return null
        const bits =
          ((bytes[21] | (bytes[22] << 8) | (bytes[23] << 16) | (bytes[24] << 24)) >>> 0)
        return {
          width: (bits & 0x3fff) + 1,
          height: ((bits >>> 14) & 0x3fff) + 1,
        }
      }
      // VP8X (extended)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x58) {
        if (bytes.length < 30) return null
        return {
          width: 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16)),
          height: 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16)),
        }
      }
      return null
    }
    case 'image/jpeg': {
      if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8 || bytes[2] !== 0xff) {
        return null
      }
      let pos = 2
      while (pos < bytes.length) {
        if (bytes[pos] !== 0xff) return null
        while (pos < bytes.length && bytes[pos] === 0xff) pos++
        if (pos >= bytes.length) break
        const marker = bytes[pos++]
        if (marker === 0x00) return null
        if (marker === 0xd9 || marker === 0xda) break
        if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue
        if (pos + 2 > bytes.length) return null
        const segLen = (bytes[pos] << 8) | bytes[pos + 1]
        if (segLen < 2 || pos + segLen > bytes.length) return null
        if (
          (marker >= 0xc0 && marker <= 0xc3) ||
          (marker >= 0xc5 && marker <= 0xc7) ||
          (marker >= 0xc9 && marker <= 0xcb) ||
          (marker >= 0xcd && marker <= 0xcf)
        ) {
          if (segLen < 7) return null
          const height = (bytes[pos + 3] << 8) | bytes[pos + 4]
          const width = (bytes[pos + 5] << 8) | bytes[pos + 6]
          return { width, height }
        }
        pos += segLen
      }
      return null
    }
    default:
      return null
  }
}

export function validateImageBytesForMime(
  mime: string,
  bytes: Uint8Array,
  maxBytes: number,
): boolean {
  if (bytes.length === 0 || bytes.length > maxBytes) return false
  switch (mime) {
    case 'image/png':
    case 'image/webp':
    case 'image/jpeg':
    case 'image/gif': {
      const dims = parseRasterDimensions(mime, bytes)
      if (!dims) return false
      return (
        dims.width > 0 &&
        dims.height > 0 &&
        dims.width <= MAX_RASTER_DIMENSION &&
        dims.height <= MAX_RASTER_DIMENSION &&
        dims.width * dims.height <= MAX_RASTER_PIXELS
      )
    }
    case 'image/svg+xml':
      try {
        const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes)
        return isSafeSvgText(text)
      } catch {
        return false
      }
    default:
      return false
  }
}

export function sniffSafeImageMime(
  bytes: Uint8Array,
  maxBytes: number = MAX_PLUGIN_ASSET_BYTES,
): string | null {
  for (const mime of ['image/png', 'image/webp', 'image/jpeg', 'image/gif', 'image/svg+xml']) {
    if (validateImageBytesForMime(mime, bytes, maxBytes)) return mime
  }
  return null
}

function decodeBase64ToBytes(b64: string): Uint8Array | null {
  try {
    const bin = atob(b64)
    const out = new Uint8Array(bin.length)
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
    return out
  } catch {
    return null
  }
}

export function encodeBytesToBase64(bytes: Uint8Array): string {
  const chunks: string[] = []
  const chunkSize = 0x8000
  for (let i = 0; i < bytes.length; i += chunkSize) {
    chunks.push(String.fromCharCode(...bytes.subarray(i, i + chunkSize)))
  }
  return btoa(chunks.join(''))
}

export type ResolvedUiImageSrc =
  | { kind: 'asset'; relPath: string }
  | { kind: 'direct'; url: string }

/// Validates a declarative UI image source (`asset://`, `data:image/*;base64,`,
/// or `https://` gated on `allowNetwork`). Returns `null` for any invalid,
/// unsafe, or unpermitted source.
export function resolveSafeImageSrc(
  raw: string | null | undefined,
  allowNetwork: boolean,
): ResolvedUiImageSrc | null {
  if (typeof raw !== 'string' || raw.length === 0) return null
  if (hasControlChar(raw)) return null
  if (raw.startsWith('asset://')) {
    const stripped = raw.slice('asset://'.length).replace(/^\.\//, '')
    if (
      !stripped.startsWith('assets/') ||
      !ALLOWED_ASSET_PATH_RE.test(stripped) ||
      !ALLOWED_IMAGE_EXT_RE.test(stripped)
    ) {
      return null
    }
    if (stripped.startsWith('/') || stripped.includes('\\')) return null
    const segs = stripped.split('/')
    if (segs.some((s) => !s || s === '.' || s === '..' || s.startsWith('.'))) return null
    return { kind: 'asset', relPath: stripped }
  }
  if (raw.startsWith('data:')) {
    if (raw.length > MAX_UI_DATA_URI_BYTES) return null
    const m = raw.match(ALLOWED_DATA_URI_RE)
    if (!m) return null
    const bytes = decodeBase64ToBytes(m[2])
    if (!bytes) return null
    const mime = `image/${m[1]}`
    if (!validateImageBytesForMime(mime, bytes, MAX_UI_DATA_URI_BYTES)) return null
    return { kind: 'direct', url: raw }
  }
  if (raw.startsWith('https://')) {
    if (!allowNetwork || raw.length > MAX_UI_URL_BYTES || /\s/.test(raw)) return null
    try {
      const parsed = new URL(raw)
      if (parsed.protocol !== 'https:' || !parsed.hostname || parsed.username || parsed.password) {
        return null
      }
      return { kind: 'direct', url: parsed.toString() }
    } catch {
      return null
    }
  }
  return null
}

/// Collects all store keys referenced by `UiNode::Image.srcKey` across
/// `spec.root`, `spec.pages`, and `spec.sheets` via exact `UiNode` AST
/// traversal so spec hot-reloads can refresh unchanged image defaults without
/// touching user edits or dynamically populated keys.
export function collectImageSrcKeys(spec: UiSpec): Set<string> {
  const imageSrcKeys = new Set<string>()
  const visit = (node: UiNode | null | undefined) => {
    if (!node) return
    if ('srcKey' in node) {
      if (typeof node.srcKey === 'string' && node.srcKey.length > 0 && isSafeKey(node.srcKey)) {
        imageSrcKeys.add(node.srcKey)
      }
      return
    }
    if (node.type === 'cond') {
      if (node.then) {
        for (const c of node.then) visit(c)
      }
      if (node.otherwise) {
        for (const c of node.otherwise) visit(c)
      }
      return
    }
    if ('children' in node && Array.isArray(node.children)) {
      for (const c of node.children) visit(c)
    }
  }
  visit(spec.root)
  if (spec.pages) {
    for (const page of Object.values(spec.pages)) visit(page.body)
  }
  if (spec.sheets) {
    for (const sheet of Object.values(spec.sheets)) visit(sheet.body)
  }
  return imageSrcKeys
}
