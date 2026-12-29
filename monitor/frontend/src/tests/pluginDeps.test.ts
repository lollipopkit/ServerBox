import { get } from 'svelte/store'
import { describe, it, expect, vi } from 'vitest'
import { render, fireEvent, waitFor } from '@testing-library/svelte'
import '@testing-library/jest-dom/vitest'
import PluginDepsModal from '../desk/webapps/PluginDepsModal.svelte'
import ReactivePluginView from '../desk/webapps/ReactivePluginView.svelte'
import type { AppDepCheckReport, AppDepInstallPlan } from '../desk/deskApi'
import type { UiActionResult, UiSpec } from '../desk/webapps/uiNode'
import { LL } from '../i18n/i18n-svelte'

const ll = get(LL)

function makeStorageReport(): AppDepCheckReport {
  return {
    host: {
      os: 'linux',
      osRaw: 'Linux',
      distroId: 'debian',
      distroName: 'Debian GNU/Linux 12 (bookworm)',
      packageManager: 'apt',
      isRoot: false,
      canAutoInstall: true,
    },
    items: [
      {
        tool: 'lsblk',
        required: true,
        group: null,
        groupSatisfied: false,
        recommended: false,
        purpose: 'List block devices',
        status: { kind: 'installed' },
        packages: ['util-linux'],
        manualOnly: false,
        manualCommand: null,
        note: null,
      },
      {
        tool: 'sfdisk',
        required: false,
        group: null,
        groupSatisfied: false,
        recommended: false,
        purpose: 'Manage partitions',
        status: { kind: 'missing' },
        packages: ['fdisk'],
        manualOnly: false,
        manualCommand: null,
        note: null,
      },
      {
        tool: 'smartctl',
        required: false,
        group: null,
        groupSatisfied: false,
        recommended: false,
        purpose: 'S.M.A.R.T. health',
        status: { kind: 'missing' },
        packages: ['smartmontools'],
        manualOnly: false,
        manualCommand: null,
        note: null,
      },
      {
        tool: 'zpool',
        required: false,
        group: null,
        groupSatisfied: false,
        recommended: false,
        purpose: 'OpenZFS storage pools',
        status: { kind: 'missing' },
        packages: ['zfsutils-linux'],
        manualOnly: true,
        manualCommand: 'sudo apt-get install -y zfsutils-linux',
        note: 'Requires OpenZFS kernel module',
      },
    ],
    missingRequiredCount: 0,
    outdatedRequiredCount: 0,
    missingOptionalCount: 2,
  }
}

function makeFirewallReport(): AppDepCheckReport {
  return {
    host: {
      os: 'linux',
      osRaw: 'Linux',
      distroId: 'ubuntu',
      distroName: 'Ubuntu 24.04 LTS',
      packageManager: 'apt',
      isRoot: true,
      canAutoInstall: true,
    },
    items: [
      {
        tool: 'ufw',
        required: true,
        group: 'firewall',
        groupSatisfied: false,
        recommended: true,
        purpose: 'Uncomplicated Firewall',
        status: { kind: 'missing' },
        packages: ['ufw'],
        manualOnly: false,
        manualCommand: null,
        note: null,
      },
      {
        tool: 'firewalld',
        required: true,
        group: 'firewall',
        groupSatisfied: false,
        recommended: false,
        purpose: 'Zone-based firewall',
        status: { kind: 'missing' },
        packages: ['firewalld'],
        manualOnly: false,
        manualCommand: null,
        note: null,
      },
    ],
    missingRequiredCount: 1,
    outdatedRequiredCount: 0,
    missingOptionalCount: 0,
  }
}

describe('PluginDepsModal', () => {
  it('preselects missing auto-installable items, keeps manualOnly non-selectable, and installs selected tools', async () => {
    const onplan = vi.fn(
      async (tools: string[]): Promise<AppDepInstallPlan> => ({
        packages: tools.length === 2 ? ['util-linux'] : ['smartmontools'],
        displayCommand: `sudo apt-get install -y -- ${tools.join(' ')}`,
        canAutoInstall: true,
      }),
    )
    const oninstall = vi.fn()
    const onclose = vi.fn()

    const { getByText, findByText } = render(PluginDepsModal, {
      title: 'Storage',
      report: makeStorageReport(),
      onplan,
      oninstall,
      onclose,
    })

    // Initial plan requests both auto-installable missing tools (sfdisk + smartctl), never zpool or lsblk.
    await waitFor(() => {
      expect(onplan).toHaveBeenCalledWith(['sfdisk', 'smartctl'])
    })

    // Deduplicated badge appears when 2 selected tools map to 1 unique package.
    expect(await findByText(ll.deskDepsDeduplicated({ count: 1 }))).toBeInTheDocument()

    // Manual-only tool shows inline manual command and is not selected.
    expect(getByText('sudo apt-get install -y zfsutils-linux')).toBeInTheDocument()

    // Deselect sfdisk -> plan updates to smartctl only.
    const sfdiskBtn = getByText('sfdisk').closest('button')!
    await fireEvent.click(sfdiskBtn)
    await waitFor(() => {
      expect(onplan).toHaveBeenLastCalledWith(['smartctl'])
    })

    // Clicking Install invokes oninstall with the selected tool, planned display command, and packages.
    const installBtn = await findByText(ll.deskDepsInstallCount({ count: 1 }))
    await fireEvent.click(installBtn)
    expect(oninstall).toHaveBeenCalledWith(
      ['smartctl'],
      'sudo apt-get install -y -- smartctl',
      ['smartmontools'],
    )
  })

  it('enforces radio exclusivity within dependency groups and defaults to recommended item', async () => {
    const onplan = vi.fn(
      async (tools: string[]): Promise<AppDepInstallPlan> => ({
        packages: tools,
        displayCommand: `apt-get install -y -- ${tools.join(' ')}`,
        canAutoInstall: true,
      }),
    )
    const oninstall = vi.fn()
    const onclose = vi.fn()

    const { getByText } = render(PluginDepsModal, {
      title: 'Firewall',
      report: makeFirewallReport(),
      preselectTools: ['ufw', 'firewalld'],
      onplan,
      oninstall,
      onclose,
    })

    // Even when both group peers are preselected, radio exclusivity picks only recommended ufw.
    await waitFor(() => {
      expect(onplan).toHaveBeenCalledWith(['ufw'])
    })

    // Clicking firewalld switches selection exclusively to firewalld.
    const fwdBtn = getByText('firewalld').closest('button')!
    await fireEvent.click(fwdBtn)
    await waitFor(() => {
      expect(onplan).toHaveBeenLastCalledWith(['firewalld'])
    })
  })

  it('focuses the dialog on open, restores focus on Escape unmount, and respects successor focus', async () => {
    const onplan = vi.fn(
      async (tools: string[]): Promise<AppDepInstallPlan> => ({
        packages: tools,
        displayCommand: `apt-get install -y -- ${tools.join(' ')}`,
        canAutoInstall: true,
      }),
    )
    const win = document.createElement('div')
    win.className = 'desk-window'
    const opener = document.createElement('button')
    opener.textContent = 'Open Deps'
    win.append(opener)
    const successor = document.createElement('button')
    successor.textContent = 'Successor Control'
    document.body.append(win, successor)

    try {
      opener.focus()
      const onclose = vi.fn()
      const first = render(PluginDepsModal, {
        target: win,
        props: {
          title: 'Firewall',
          report: makeFirewallReport(),
          onplan,
          oninstall: vi.fn(),
          onclose,
        },
      })

      const dialog = first.getByRole('dialog', { name: `${ll.deskDeps()} · Firewall` })
      expect(dialog).toHaveFocus()

      // Clicking the scrim outside the dialog invokes onclose.
      await fireEvent.mouseDown(dialog.parentElement!)
      expect(onclose).toHaveBeenCalledTimes(1)

      await fireEvent.keyDown(dialog, { key: 'Escape' })
      expect(onclose).toHaveBeenCalledTimes(2)
      first.unmount()
      expect(opener).toHaveFocus()

      // If focus has already moved outside this window (e.g. to a successor
      // dialog or another desk window) before unmount, closing the modal must
      // not steal focus back to the original opener.
      opener.focus()
      const second = render(PluginDepsModal, {
        target: win,
        props: {
          title: 'Firewall',
          report: makeFirewallReport(),
          onplan,
          oninstall: vi.fn(),
          onclose: vi.fn(),
        },
      })
      expect(second.getByRole('dialog')).toHaveFocus()
      successor.focus()
      expect(successor).toHaveFocus()
      second.unmount()
      expect(successor).toHaveFocus()
    } finally {
      win.remove()
      successor.remove()
    }
  })
})

describe('ReactivePluginView openDeps integration', () => {
  it('forwards both UiActionSpec openDeps and UiEffect openDeps to onopendeps', async () => {
    const onopendeps = vi.fn()
    const onaction = vi.fn(async (actionId: string): Promise<UiActionResult> => {
      if (actionId === 'run_bench') {
        return {
          patch: {},
          effects: [{ type: 'openDeps', tools: ['bash'] }],
        }
      }
      return { patch: {} }
    })

    const spec: UiSpec = {
      version: 1,
      initialState: {},
      root: {
        type: 'column',
        children: [
          {
            type: 'button',
            id: 'btn_direct',
            label: 'Install mdadm',
            action: { kind: 'openDeps', tools: ['mdadm'] },
          },
          {
            type: 'button',
            id: 'btn_effect',
            label: 'Start YABS',
            action: { kind: 'remote', action: 'run_bench' },
          },
        ],
      },
    }

    const { getByText } = render(ReactivePluginView, {
      spec,
      onaction,
      onopendeps,
    })

    await fireEvent.click(getByText('Install mdadm'))
    expect(onopendeps).toHaveBeenCalledWith(['mdadm'])
    expect(onaction).not.toHaveBeenCalled()

    await fireEvent.click(getByText('Start YABS'))
    await waitFor(() => {
      expect(onopendeps).toHaveBeenCalledWith(['bash'])
    })
  })
})
