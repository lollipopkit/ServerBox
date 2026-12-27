/// Agent mode's state on one desk: the account's tasks, the one open, and
/// the agent's event stream that keeps both current (`/agent/events`). The
/// tasks run on the agent: this only shows them and passes on what the
/// account says.

import { SvelteMap, SvelteSet } from 'svelte/reactivity'
import { sessionOf, type ServerEntry } from '../../lib/servers.svelte'
import { errorText } from '../../lib/errorText'
import { rewrite } from '../../lib/rewrite'
import { Draft } from './attachments.svelte'
import { agentApi, type Answer, type Entry, type Flow, type FlowDetail, type FlowStatus, type LiveOutput, type OutLine, type Pending, type PermissionMode, type Choices, type TaskChoice } from '../../lib/agentApi'

const RETRY_MIN_MS = 1000
const RETRY_MAX_MS = 30_000
const TAIL = 6
/// Kept of the running command in the open task; the agent keeps as many.
const LIVE_LINES = 2000

/// Something the account should know while looking elsewhere.
export interface AgentNotice {
  id: string
  title: string
  text: string
  status: FlowStatus
}

/// A menubar command for Agent mode's views: start a task from the prompt,
/// open every finished task, go to the previous or next step.
export interface AgentRequest {
  kind: 'new' | 'history' | 'step'
  /// For `step`: -1 or 1.
  d?: number
  n: number
  /// When it was asked: a view mounted by the ask still takes it.
  at: number
}

/// The events of a task that came while it was being read.
interface Meanwhile {
  id: string
  events: Record<string, unknown>[]
}

/// The events [`AgentStore.#follow`] takes. The output's lines are not among
/// them: they are added to what is there, and the answer has those it had.
const FOLLOWED = new Set<unknown>(['flow', 'pending', 'event'])

export class AgentStore {
  readonly entry: ServerEntry
  flows = $state<Flow[]>([])
  loaded = $state(false)
  configured = $state(false)
  hostname = $state('')
  maxRunning = $state(3)
  defaultMode = $state<PermissionMode>('manual')
  bypassAllowed = $state(true)
  /// The models and thinking levels a task may run with; null until read,
  /// or from an agent that does not say.
  choices = $state<Choices | null>(null)
  error = $state<string | null>(null)
  /// The event stream is up: what is shown is current.
  live = $state(false)
  /// The task open in the flow view, whole.
  detail = $state<FlowDetail | null>(null)
  openId = $state<string | null>(null)
  /// Drafts by task id; `''` is the composer's new task. Not reactive: a
  /// view reads one in a `$derived`, which may create it, and what changes
  /// is each draft's own state.
  // eslint-disable-next-line svelte/prefer-svelte-reactivity
  readonly #drafts = new Map<string, Draft>()
  /// Tasks whose reply is currently in flight, kept on the store so closing
  /// and reopening a task view never loses the pending send state.
  readonly sendingTo = new SvelteSet<string>()
  /// Last reply error per task id, kept across flow view remounts.
  readonly refused = new SvelteMap<string, string>()
  /// Tracks the latest live output identity per flow so `f.tail` resets cleanly
  /// across tool/attempt switches even when the flow is not open, and lagging
  /// SSE frames from an older attempt are ignored.
  // eslint-disable-next-line svelte/prefer-svelte-reactivity
  readonly #tailMeta = new Map<string, { toolCallId: string; attempt?: number }>()
  /// The words the model is writing now in the open task.
  streaming = $state('')
  notice = $state<AgentNotice | null>(null)
  /// What the menubar's Agent menus last asked the views for; [n] tells two
  /// asks for the same thing apart.
  request = $state<AgentRequest | null>(null)

  #abort: AbortController | null = null
  #retry = RETRY_MIN_MS
  #noticeTimer: ReturnType<typeof setTimeout> | null = null
  #detailSeq = 0
  #meanwhile: Meanwhile | null = null
  /// The default mode being saved: one at a time, and a task started
  /// meanwhile waits for it, so it starts in the mode shown.
  #modeSave: Promise<void> = Promise.resolve()
  /// Bumped as a mode save starts: a listing asked for before it does not
  /// put the old mode back.
  #modeSeq = 0

  constructor(entry: ServerEntry) {
    this.entry = sessionOf(entry)
  }

  get running(): number {
    return this.flows.filter((f) => f.status === 'running').length
  }

  get atLimit(): boolean {
    return this.running >= this.maxRunning
  }

  ask(kind: AgentRequest['kind'], d?: number): void {
    this.request = { kind, d, n: (this.request?.n ?? 0) + 1, at: Date.now() }
  }

  /// Starts listening; idempotent.
  start(): void {
    if (this.#abort) return
    this.#abort = new AbortController()
    void this.refresh()
    void this.#listen(this.#abort.signal)
  }

  stop(): void {
    this.#abort?.abort()
    this.#abort = null
    this.live = false
    if (this.#noticeTimer) clearTimeout(this.#noticeTimer)
  }

  async refresh(): Promise<void> {
    const modeSeq = this.#modeSeq
    try {
      const list = await agentApi.list(this.entry)
      this.flows = list.flows
      // eslint-disable-next-line svelte/prefer-svelte-reactivity
      const activeIds = new Set(
        list.flows
          .filter((f) => f.status === 'running' || f.status === 'queued' || f.status === 'waiting')
          .map((f) => f.id),
      )
      for (const id of this.#tailMeta.keys()) {
        if (!activeIds.has(id)) this.#tailMeta.delete(id)
      }
      this.configured = list.configured
      this.hostname = list.hostname
      this.maxRunning = list.maxRunning
      if (modeSeq === this.#modeSeq) this.defaultMode = list.defaultMode ?? 'manual'
      this.bypassAllowed = list.bypassAllowed ?? true
      this.error = null
      if (list.configured) void this.#loadChoices()
    } catch (e) {
      this.error = errorText(e)
    } finally {
      this.loaded = true
    }
    if (this.openId) await this.#loadDetail(this.openId)
  }

  async #loadChoices(): Promise<void> {
    try {
      this.choices = await agentApi.choices(this.entry)
    } catch {
      // An agent from before choices: the machine's model, nothing to pick.
      this.choices = null
    }
  }

  async #listen(signal: AbortSignal): Promise<void> {
    // `start` has just listed the tasks.
    let first = true
    while (!signal.aborted) {
      try {
        await agentApi.events(
          this.entry,
          signal,
          (e) => this.#onEvent(e),
          () => {
            this.live = true
            this.#retry = RETRY_MIN_MS
            // Whatever happened while away.
            if (!first) void this.refresh()
            first = false
          },
        )
      } catch {
        // Refused or broken: tried again below.
      }
      this.live = false
      if (signal.aborted) return
      await new Promise((r) => setTimeout(r, this.#retry))
      this.#retry = Math.min(RETRY_MAX_MS, this.#retry * 2)
    }
  }

  // ---------------------------------------------------------------------------

  async open(id: string): Promise<void> {
    if (this.openId !== id) {
      this.openId = id
      this.detail = null
      this.streaming = ''
    }
    if (this.notice?.id === id) this.notice = null
    await this.#loadDetail(id)
  }

  draft(key: string): Draft {
    let d = this.#drafts.get(key)
    if (!d) {
      d = new Draft(this.entry)
      this.#drafts.set(key, d)
    }
    return d
  }

  #dropDraft(id: string) {
    this.#drafts.get(id)?.clear(true)
    this.#drafts.delete(id)
    this.sendingTo.delete(id)
    this.refused.delete(id)
  }

  close(): void {
    this.openId = null
    this.detail = null
    this.streaming = ''
  }

  async #loadDetail(id: string): Promise<void> {
    const seq = ++this.#detailSeq
    const meanwhile: Meanwhile = { id, events: [] }
    this.#meanwhile = meanwhile
    const streaming = this.streaming
    try {
      const d = await agentApi.detail(this.entry, id)
      // A later open, or a close, wins.
      if (seq !== this.#detailSeq || this.openId !== id) return
      this.detail = d
      if (d.output) {
        this.#tailMeta.set(id, { toolCallId: d.output.toolCallId, attempt: d.output.attempt })
      } else {
        this.#tailMeta.delete(id)
      }
      this.#upsert(d.flow)
      // The answer is from somewhere in between, so the events are gone
      // through again on it: they end at the latest whatever it had already.
      this.streaming = streaming
      for (const e of meanwhile.events) this.#follow(e)
    } catch (e) {
      if (seq === this.#detailSeq) this.error = errorText(e)
    } finally {
      if (this.#meanwhile === meanwhile) this.#meanwhile = null
    }
  }

  /// Makes [mode] the one new tasks start in, as the permissions page does.
  setDefaultMode(mode: PermissionMode): Promise<void> {
    const save = this.#modeSave.then(async () => {
      this.#modeSeq++
      const prev = this.defaultMode
      this.defaultMode = mode
      try {
        const read = () => agentApi.permissions(this.entry)
        const saved = await rewrite(await read(), read, (now) =>
          agentApi.savePermissions(this.entry, { ...now.permissions, defaultMode: mode }, now.revision),
        )
        this.defaultMode = saved.permissions.defaultMode
      } catch (e) {
        this.defaultMode = prev
        throw e
      }
    })
    this.#modeSave = save.catch(() => {})
    return save
  }

  /// A new task, in the mode new tasks start in.
  async startFlow(prompt: string, files: string[] = [], choice: TaskChoice = {}): Promise<Flow> {
    await this.#modeSave
    const f = await agentApi.start(this.entry, prompt, undefined, files, choice)
    this.#upsert(f)
    return f
  }

  async reply(id: string, text: string, files: string[] = [], choice: TaskChoice = {}): Promise<void> {
    const f = await agentApi.reply(this.entry, id, text, files, choice)
    this.#tailMeta.delete(id)
    if (this.detail?.flow.id === id) this.detail.output = null
    this.#upsert(f)
  }

  async answer(id: string, answer: Answer): Promise<void> {
    await agentApi.answer(this.entry, id, answer)
    // Taken: what was asked goes now, before the agent says so.
    if (this.detail?.flow.id === id && this.detail.pending?.id === answer.id) this.detail.pending = null
  }

  async stopFlow(id: string): Promise<void> {
    await agentApi.stop(this.entry, id)
  }

  async remove(id: string): Promise<void> {
    await agentApi.remove(this.entry, id)
    this.flows = this.flows.filter((f) => f.id !== id)
    if (this.openId === id) this.close()
    this.#dropDraft(id)
    this.#tailMeta.delete(id)
  }

  dismissNotice(): void {
    this.notice = null
  }

  // ---------------------------------------------------------------------------

  #upsert(f: Flow): void {
    const at = this.flows.findIndex((x) => x.id === f.id)
    if (at < 0) this.flows = [f, ...this.flows]
    else this.flows[at] = f
    if (this.detail?.flow.id === f.id) this.detail.flow = f
  }

  /// What says how a task stands rather than what was added to it: the same
  /// after it is gone through twice.
  #follow(e: Record<string, unknown>): void {
    switch (e.type) {
      case 'flow': {
        const f = e.flow as Flow
        if (f.status !== 'running' && f.status !== 'queued' && f.status !== 'waiting') {
          this.#tailMeta.delete(f.id)
          if (this.detail?.flow.id === f.id) {
            this.detail.output = null
            this.streaming = ''
          }
        }
        this.#upsert(f)
        break
      }
      case 'pending':
        if (this.detail && this.detail.flow.id === e.id) this.detail.pending = (e.pending as Pending | null) ?? null
        break
      case 'event':
        if (this.detail?.flow.id === e.id) this.#piEvent(e.event as Record<string, unknown>)
        break
    }
  }

  #onEvent(e: Record<string, unknown>): void {
    const read = this.#meanwhile
    if (read && read.id === (e.type === 'flow' ? (e.flow as Flow).id : e.id) && FOLLOWED.has(e.type)) read.events.push(e)
    switch (e.type) {
      case 'flow': {
        const f = e.flow as Flow
        const before = this.flows.find((x) => x.id === f.id)?.status
        this.#follow(e)
        if (before !== f.status) this.#maybeNotify(f)
        break
      }
      case 'pending':
      case 'event':
        this.#follow(e)
        break
      case 'removed':
        this.flows = this.flows.filter((f) => f.id !== e.id)
        if (this.openId === e.id) this.close()
        this.#dropDraft(String(e.id))
        this.#tailMeta.delete(String(e.id))
        break
      case 'output':
        this.#output(
          e.id as string,
          e.toolCallId as string,
          e.lines as OutLine[],
          typeof e.attempt === 'number' ? e.attempt : undefined,
        )
        break
      case 'resync':
        void this.refresh()
        break
    }
  }

  #output(id: string, toolCallId: string, lines: OutLine[], attempt?: number): void {
    const f = this.flows.find((x) => x.id === id)
    const d = this.detail
    const openOut = d?.flow.id === id ? d.output : null
    const tailMeta = this.#tailMeta.get(id)
    const knownAttempt =
      openOut?.attempt !== undefined && tailMeta?.attempt !== undefined
        ? Math.max(openOut.attempt, tailMeta.attempt)
        : (openOut?.attempt ?? tailMeta?.attempt)
    if (attempt !== undefined && knownAttempt !== undefined && attempt < knownAttempt) {
      return
    }
    const resetTail =
      tailMeta !== undefined &&
      (tailMeta.toolCallId !== toolCallId || tailMeta.attempt !== attempt)
    this.#tailMeta.set(id, { toolCallId, attempt })
    if (f) {
      const prevTail = resetTail ? [] : (f.tail ?? [])
      f.tail = [...prevTail, ...lines].slice(-TAIL)
    }
    if (d?.flow.id !== id) return
    const sameAttempt = d.output?.toolCallId === toolCallId && d.output.attempt === attempt
    const out: LiveOutput = sameAttempt && d.output ? d.output : { toolCallId, lines: [], omitted: 0 }
    const all = [...out.lines, ...lines]
    const over = Math.max(0, all.length - LIVE_LINES)
    const next: LiveOutput = { toolCallId, lines: over ? all.slice(over) : all, omitted: out.omitted + over }
    if (attempt !== undefined) next.attempt = attempt
    d.output = next
  }

  #piEvent(e: Record<string, unknown>): void {
    const d = this.detail
    if (!d) return
    switch (e.type) {
      case 'entry_added': {
        const entry = e.entry as Entry | undefined
        if (!entry) return
        if (!d.entries.some((x) => x.id === entry.id)) d.entries = [...d.entries, entry].sort((a, b) => a.seq - b.seq)
        if (entry.message?.role === 'assistant') this.streaming = ''
        if (entry.message?.role === 'toolResult' && d.output?.toolCallId === entry.message.toolCallId) d.output = null
        break
      }
      case 'message_update': {
        const ame = e.event as { type?: string; delta?: string } | undefined
        if (ame?.type === 'text_delta' && typeof ame.delta === 'string') this.streaming += ame.delta
        break
      }
      case 'message_start':
        this.streaming = ''
        break
    }
  }

  #maybeNotify(f: Flow): void {
    if (this.openId === f.id) return
    if (f.status !== 'done' && f.status !== 'failed' && f.status !== 'waiting') return
    if (this.#noticeTimer) clearTimeout(this.#noticeTimer)
    this.notice = { id: f.id, title: f.title, text: f.line, status: f.status }
    this.#noticeTimer = setTimeout(() => (this.notice = null), 6000)
  }
}
