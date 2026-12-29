import { describe, expect, it } from 'vitest'
import {
  badgeToneOf,
  collectImageSrcKeys,
  computeUniqueRowKeys,
  createNullRecord,
  evalDerivedMap,
  getOwn,
  interpolateTemplate,
  isSafeKey,
  isSafeSvgText,
  resolveSafeImageSrc,
  safeRatio,
  toneColor,
  type UiActionResult,
  type UiActionSpec,
  type UiNode,
  type UiSpec,
} from '../desk/webapps/uiNode'

function collect(node: UiNode, nodeTypes: Set<string>, actionKinds: Set<string>) {
  nodeTypes.add(node.type)
  const recordAction = (a: UiActionSpec | null | undefined) => {
    if (a) actionKinds.add(a.kind)
  }
  switch (node.type) {
    case 'column':
    case 'row':
    case 'grid':
    case 'card':
    case 'settingsGroup':
    case 'expand':
      for (const c of node.children ?? []) collect(c, nodeTypes, actionKinds)
      break
    case 'cond':
      for (const c of node.then ?? []) collect(c, nodeTypes, actionKinds)
      for (const c of node.otherwise ?? []) collect(c, nodeTypes, actionKinds)
      break
    case 'listTile':
    case 'button':
    case 'switch':
    case 'tabs':
    case 'select':
    case 'chipGroup':
    case 'sort':
    case 'banner':
    case 'empty':
      recordAction(node.action)
      break
    case 'dataTable':
      recordAction(node.rowAction)
      break
    case 'itemList':
      recordAction(node.toggleAction)
      recordAction(node.rowAction)
      for (const m of node.menuActions ?? []) recordAction(m.action)
      break
  }
}

describe('shared UiNode golden JSON contract', () => {
  it('covers all UiNode, UiActionSpec, UiDerivedOp, and UiEffect variants', async () => {
    const raw = (
      await import('../../../../crates/sbm_app_runtime/tests/fixtures/ui_node_golden.json')
    ).default as unknown as {
      spec: UiSpec
      actionResult: UiActionResult
    }

    const nodeTypes = new Set<string>()
    const actionKinds = new Set<string>()
    collect(raw.spec.root, nodeTypes, actionKinds)
    for (const s of Object.values(raw.spec.sheets ?? {})) {
      collect(s.body, nodeTypes, actionKinds)
      if (s.submitAction) actionKinds.add(s.submitAction.kind)
    }
    for (const p of Object.values(raw.spec.pages ?? {})) {
      collect(p.body, nodeTypes, actionKinds)
    }
    for (const h of raw.spec.headerActions ?? []) actionKinds.add(h.action.kind)
    if (raw.spec.fab) actionKinds.add(raw.spec.fab.action.kind)

    for (const t of [
      'column', 'row', 'grid', 'card', 'settingsGroup', 'listTile', 'kvRow', 'stat',
      'badge', 'text', 'markdown', 'logView', 'progress', 'button', 'input', 'switch',
      'table', 'tabs', 'select', 'chipGroup', 'searchBar', 'sort', 'dataTable', 'cond',
      'sectionHeader', 'banner', 'expand', 'itemList', 'sparkline', 'timeSeriesChart',
      'heatGrid', 'image', 'divider', 'hidden', 'empty',
    ]) {
      expect(nodeTypes.has(t), `missing node type: ${t}`).toBe(true)
    }

    for (const k of ['set', 'toggle', 'openSheet', 'closeSheet', 'pushPage', 'popPage', 'copy', 'openDeps', 'remote']) {
      expect(actionKinds.has(k), `missing action kind: ${k}`).toBe(true)
    }

    const derivedOps = new Set<string>((raw.spec.derived ?? []).flatMap((d) => d.ops.map((o) => o.op)))
    for (const op of ['search', 'filterEq', 'sort', 'count', 'sum', 'findBy']) {
      expect(derivedOps.has(op), `missing derived op: ${op}`).toBe(true)
    }

    const effectTypes = new Set<string>((raw.actionResult.effects ?? []).map((e) => e.type))
    for (const et of ['toast', 'openSheet', 'closeSheet', 'pushPage', 'popPage', 'copy', 'trigger', 'runJob', 'openDeps']) {
      expect(effectTypes.has(et), `missing effect type: ${et}`).toBe(true)
    }

    const computed = evalDerivedMap(raw.spec.derived, raw.spec.initialState)
    expect(computed.itemCount).toBe(2)
    expect(computed.totalMem).toBe(320)
    expect((computed.filteredItems as Array<{ id: string }>)[0].id).toBe('row-2')
    expect((computed.selectedItem as { name: string }).name).toBe('nginx')
    expect(interpolateTemplate(raw.spec.pages!.detail.title, raw.spec.initialState, computed)).toBe('Item row-1')
    expect(computeUniqueRowKeys([{ id: 'a' }, { id: 'a' }], 'id')).toEqual(['k_a', 'k_a#1'])
    expect(safeRatio('1.5')).toBe(1)
    expect(safeRatio('-0.2')).toBe(0)
    expect(toneColor('danger')).toBe('var(--color-danger)')
    expect(badgeToneOf('info')).toBe('accent')
  })

  it('prevents prototype-chain lookups and unsafe keys', () => {
    expect(isSafeKey('__proto__')).toBe(false)
    expect(isSafeKey('constructor')).toBe(false)
    expect(isSafeKey('prototype')).toBe(false)
    expect(isSafeKey('normalKey')).toBe(true)

    const store: Record<string, unknown> = { items: [{ name: 'nginx' }] }
    const out = evalDerivedMap(
      [
        { id: '__proto__', source: 'items', ops: [{ op: 'count' }] },
        { id: 'ctorVal', source: 'constructor', ops: [] },
        { id: 'toStrVal', source: 'toString', ops: [] },
      ],
      store,
    )
    expect(Object.getPrototypeOf(out)).toBeNull()
    expect(getOwn(out, '__proto__')).toBeUndefined()
    expect(getOwn(out, 'ctorVal')).toBeUndefined()
    expect(getOwn(out, 'toStrVal')).toBeUndefined()

    expect(interpolateTemplate('{{constructor}}|{{toString}}|{{name}}', store, out, { name: 'ok' })).toBe('||ok')
    expect(computeUniqueRowKeys([{ id: 'a' }], 'constructor')).toEqual(['__idx_0'])

    const clean = createNullRecord<number>()
    expect(Object.getPrototypeOf(clean)).toBeNull()
    expect(getOwn(clean, 'toString')).toBeUndefined()
  })

  it('validates UI image URIs, network permission gating, and SVG safety', () => {
    expect(resolveSafeImageSrc('asset://assets/icon.png', false)).toEqual({
      kind: 'asset',
      relPath: 'assets/icon.png',
    })
    expect(resolveSafeImageSrc('asset://../escape.png', true)).toBeNull()
    expect(resolveSafeImageSrc('asset://icon.png', true)).toBeNull()
    expect(resolveSafeImageSrc('asset://assets/payload.wasm', true)).toBeNull()

    expect(resolveSafeImageSrc('https://cdn.example.com/a.png', false)).toBeNull()
    expect(resolveSafeImageSrc('https://cdn.example.com/a.png', true)).toEqual({
      kind: 'direct',
      url: 'https://cdn.example.com/a.png',
    })
    expect(resolveSafeImageSrc('http://cdn.example.com/a.png', true)).toBeNull()
    expect(resolveSafeImageSrc('https://user:pass@cdn.example.com/a.png', true)).toBeNull()
    expect(resolveSafeImageSrc('javascript:alert(1)', true)).toBeNull()

    const safeSvg = '<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
    const safeSvgUri = `data:image/svg+xml;base64,${btoa(safeSvg)}`
    expect(resolveSafeImageSrc(safeSvgUri, false)).toEqual({
      kind: 'direct',
      url: safeSvgUri,
    })

    const xssSvgUri = `data:image/svg+xml;base64,${btoa('<svg onload="alert(1)"><script>x()</script></svg>')}`
    expect(resolveSafeImageSrc(xssSvgUri, true)).toBeNull()
    expect(isSafeSvgText('<svg><image href="https://evil.test/x.png"/></svg>')).toBe(false)
    expect(
      isSafeSvgText(
        '<svg xmlns="http://www.w3.org/2000/svg" xmlns:s="http://www.w3.org/2000/svg"><s:script>alert(1)</s:script></svg>',
      ),
    ).toBe(false)
    expect(
      isSafeSvgText(
        '<?xml-stylesheet type="text/css" href="https://evil.test/x.css"?><svg xmlns="http://www.w3.org/2000/svg"/>',
      ),
    ).toBe(false)
    expect(
      isSafeSvgText('<!--<svg--><html xmlns="http://www.w3.org/1999/xhtml"><script>alert(1)</script></html>'),
    ).toBe(false)
    expect(
      isSafeSvgText('<svg xmlns="http://www.w3.org/2000/svg"><style>rect{fill:&#x75;rl(https://evil.test/x)}</style></svg>'),
    ).toBe(false)
    expect(
      isSafeSvgText('<svg xmlns="http://www.w3.org/2000/svg"><rect style="fill:\\75rl(https://evil.test/x)"/></svg>'),
    ).toBe(false)
    expect(
      isSafeSvgText('<svg xmlns="http://www.w3.org/2000/svg"><rect fill="\\75rl(https://evil.test/x)"/></svg>'),
    ).toBe(false)
    // Invalid raster magic bytes in data:image/png must be rejected.
    expect(resolveSafeImageSrc(`data:image/png;base64,${btoa('not-a-png')}`, true)).toBeNull()
    // Raster pixel-bomb header (12000x12000 PNG) must be rejected before decode.
    const bombPng = new Uint8Array([
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
      0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x2e, 0xe0, 0x00, 0x00, 0x2e, 0xe0,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])
    const bombPngUri = `data:image/png;base64,${btoa(String.fromCharCode(...bombPng))}`
    expect(resolveSafeImageSrc(bombPngUri, true)).toBeNull()
    expect(isSafeSvgText('<svg><defs><g id="a"/></defs><use href="#a"/></svg>')).toBe(true)
    // Exponential feMerge filter DAG (2^30 expanded layers) must be rejected, while
    // a small drop-shadow/merge filter remains allowed.
    let feBomb = '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="b"><feGaussianBlur result="r0"/>'
    for (let i = 1; i <= 30; i++) {
      feBomb += `<feMerge result="r${i}"><feMergeNode in="r${i - 1}"/><feMergeNode in="r${i - 1}"/></feMerge>`
    }
    feBomb += '</filter></defs><rect filter="url(#b)" width="10" height="10"/></svg>'
    expect(isSafeSvgText(feBomb)).toBe(false)
    expect(
      isSafeSvgText(
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur stdDeviation="2" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs><rect width="8" height="8"/></svg>',
      ),
    ).toBe(true)

    const sampleSpec: UiSpec = {
      version: 1,
      initialState: { hero: 'asset://assets/v2.png', q: '', preview: 'https://a.test/1.png' },
      root: {
        type: 'column',
        children: [
          { type: 'image', srcKey: 'hero' },
          { type: 'searchBar', id: 's', bind: 'q' },
          { type: 'image', srcKey: 'preview' },
        ],
      },
      sheets: {
        detail: {
          title: 'Detail',
          body: { type: 'image', srcKey: 'sheetImg' },
        },
      },
    }
    const imageSrcKeys = collectImageSrcKeys(sampleSpec)
    expect([...imageSrcKeys].sort()).toEqual(['hero', 'preview', 'sheetImg'])
  })
})
