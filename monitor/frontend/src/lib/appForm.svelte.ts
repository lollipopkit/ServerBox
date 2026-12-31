/// A form of what an app declares: its settings, or a command's arguments. The
/// agent checks what is entered, so a value is sent as it was typed.

import type { TranslationFunctions } from '../i18n/i18n-types'
import type { AppSetting, AppSettingProblem } from '../types'

export class AppForm {
  fields = $state.raw<AppSetting[]>([])
  /// By key, as typed; a number too.
  typed = $state<Record<string, string>>({})
  flags = $state<Record<string, boolean>>({})
  /// Secrets that are set and left as they are.
  kept = $state<Record<string, boolean>>({})
  problems = $state<Record<string, AppSettingProblem>>({})
  readonly onlyChanged: boolean
  #initial: Record<string, unknown> = {}
  #initiallySet: Record<string, boolean> = {}

  constructor(fields: AppSetting[] = [], onlyChanged = false) {
    this.onlyChanged = onlyChanged
    this.show(fields)
  }

  show(fields: AppSetting[]) {
    this.typed = Object.fromEntries(fields.map((f) => [f.key, f.type === 'bool' ? '' : String(f.value ?? '')]))
    this.flags = Object.fromEntries(fields.filter((f) => f.type === 'bool').map((f) => [f.key, f.value === true]))
    this.kept = Object.fromEntries(fields.filter((f) => f.type === 'secret').map((f) => [f.key, f.set]))
    this.problems = {}
    this.fields = fields
    this.#initiallySet = Object.fromEntries(fields.filter((f) => f.type === 'secret' && f.set).map((f) => [f.key, true]))
    this.#initial = Object.fromEntries(fields.map((f) => [f.key, this.#entered(f)]))
  }

  /// Every value (or only modified / required-unset fields when [onlyChanged]
  /// is true): null is a field's default, and leaves a secret as it is.
  get values(): Record<string, unknown> {
    const out: Record<string, unknown> = {}
    for (const f of this.fields) {
      const next = this.#entered(f)
      if (!this.onlyChanged) {
        out[f.key] = next
        continue
      }
      if (f.type === 'secret') {
        const text = this.typed[f.key]
        if (text) {
          out[f.key] = text
        } else if (!this.kept[f.key] && (this.#initiallySet[f.key] || f.required)) {
          out[f.key] = ''
        }
        continue
      }
      const initial = this.#initial[f.key]
      if (next !== initial || (f.required && (next === null || next === ''))) {
        out[f.key] = next
      }
    }
    return out
  }

  #entered(f: AppSetting): unknown {
    const text = this.typed[f.key]
    switch (f.type) {
      case 'bool':
        return this.flags[f.key]
      case 'secret':
        return !text && this.kept[f.key] ? null : text
      case 'number': {
        const n = text.trim()
        return n === '' ? null : Number.isFinite(Number(n)) ? Number(n) : n
      }
      default:
        return text === '' ? null : text
    }
  }

  edited(key: string) {
    delete this.problems[key]
  }

  /// Takes the secret [key] away once saved.
  clearSecret(key: string) {
    this.kept[key] = false
    this.typed[key] = ''
    delete this.problems[key]
  }
}

/// What is wrong with [field], in the panel's language.
export function problemText(field: AppSetting, problem: AppSettingProblem, ll: TranslationFunctions): string {
  switch (problem) {
    case 'required':
      return ll.settingsAppSettingRequired()
    case 'wrongType':
      return ll.settingsAppSettingNumber()
    case 'notWhole':
      return ll.settingsAppSettingWhole()
    case 'tooLong':
      return ll.settingsAppSettingTooLong({ max: 'maxLength' in field && field.maxLength ? field.maxLength : 4096 })
    case 'outOfRange':
      if (field.type !== 'number') break
      if (field.min !== undefined && field.max !== undefined) return ll.settingsAppSettingRange({ min: field.min, max: field.max })
      if (field.min !== undefined) return ll.settingsAppSettingMin({ min: field.min })
      if (field.max !== undefined) return ll.settingsAppSettingMax({ max: field.max })
  }
  return ll.settingsAppSettingInvalid()
}

/// A command's arguments as a form's fields, each at its default.
export function argumentFields(args: AppSettingDefault[] | undefined): AppSetting[] {
  return (args ?? []).map((arg) => ({ ...arg, value: 'default' in arg ? (arg.default ?? null) : arg.type === 'bool' ? false : null, set: false }) as AppSetting)
}

type AppSettingDefault = import('../types').AppSettingDef & { default?: string | number | boolean }
