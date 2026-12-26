/// Commands installed apps offer (`commands` in their manifests), and where
/// each may be run.

import type { AppCommand, AppCommandContext, InstalledApp } from '../types'

export interface OfferedCommand {
  app: InstalledApp
  command: AppCommand
}

/// Those of [apps] that run on a [kind], each app's in its own order; none of an
/// app that is not approved, stopped or withdrawn.
export function commandsOn(apps: InstalledApp[], kinds: AppCommandContext[]): OfferedCommand[] {
  return apps
    .filter((app) => app.approved_permissions && !app.stopped && !app.revoked)
    .flatMap((app) =>
      (app.manifest.commands ?? [])
        .filter((command) => command.contexts.some((c) => kinds.includes(c)))
        .map((command) => ({ app, command })),
    )
}

/// A manifest's `Mod+Shift+K` as the desk's menus write shortcuts.
export function shortcutText(shortcut: string): string {
  const signs: Record<string, string> = { Mod: '⌘', Alt: '⌥', Shift: '⇧' }
  return shortcut
    .split('+')
    .map((part) => signs[part] ?? part)
    .join('')
}
