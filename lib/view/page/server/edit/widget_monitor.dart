part of 'edit.dart';

extension _MonitorWidgets on _ServerEditPageState {
  Widget _buildMonitorHttpFields() {
    const addr = 'https://127.0.0.1:3770';
    final hasTailscaleAccounts = ref.watch(
      tailscaleAccountProvider.select((s) => s.accounts.isNotEmpty),
    );
    return ListenableBuilder(
      listenable: Listenable.merge([
        _monitor.addrCtrl,
        _dismissedMonHintKey,
        _useSsh,
        _monitor.allowInsecure,
      ]),
      builder: (context, _) {
        final rawAddr = _monitor.addrCtrl.text.trim();
        final isHttp = rawAddr.toLowerCase().startsWith('http://');
        final needsInsecure = plaintextNeedsOptIn(
          Uri.tryParse(rawAddr) ?? Uri(),
        );
        final plain =
            isHttp && (needsInsecure || _monitor.allowInsecure.value);
        final monHint = detectMonitorUrlHint(_monitor.addrCtrl.text);
        final showMonHint =
            monHint != null && _dismissedMonHintKey.value != monHint.key;
        final motionDuration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : Durations.short4;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Input(
              controller: _monitor.addrCtrl,
              type: TextInputType.url,
              icon: MingCute.web_line,
              label: 'URL',
              hint: addr,
              suggestion: false,
            ),
            _HostHintReveal(
              hint: showMonHint ? monHint : null,
              builder: (context, activeHint) => _buildSimpleHostHintCallout(
                activeHint,
                forMonitor: true,
                hasTailscaleAccounts: hasTailscaleAccounts,
                probing: false,
              ),
            ),
            Input(
              controller: _monitor.pwdCtrl,
              type: TextInputType.visiblePassword,
              icon: MingCute.lock_line,
              label: 'Monitor ${libL10n.pwd}',
              obscureText: true,
              onReveal: _revealStored(_monitor.pwdCtrl),
              suggestion: false,
            ),
            if (!_useSsh.value) _buildSimpleViaCard(forMonitor: true),
            if (_monitor.tlsAddr != null) _buildMonitorCert(),
            Reveal(
              open: plain,
              duration: Durations.short4,
              children: [
                IgnorePointer(
                  ignoring: !plain,
                  child: AnimatedOpacity(
                    opacity: plain ? 1 : 0,
                    duration: motionDuration,
                    curve: Curves.easeOutCubic,
                    child: _buildPlainHttpCallout(),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  /// The warning a plaintext URL raises, with the permission it is about
  /// inside it.
  ///
  /// `Allow HTTP` is not a setting that happens to sit near a warning — it *is*
  /// the warning's answer, and the app refuses to call a plain-http URL
  /// outside loopback without it. Separated, the switch read as an option and
  /// the warning read as something that had already been decided.
  Widget _buildPlainHttpCallout() {
    final scheme = Theme.of(context).colorScheme;
    return CardX(
      // Lifted off the colour every other row uses. This is the one thing on
      // the page that is not a field but a warning about one, and on the card
      // colour it read as another field that had failed to draw.
      color: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.all(13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 19,
                  color: scheme.error,
                ),
                const SizedBox(width: 9),
                // Both lines beside the icon rather than the heading alone:
                // the icon marks the whole warning, and a body that started
                // back at the card's edge put the two halves of one paragraph
                // on two different margins.
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.plainHttpTitle,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Text(
                        l10n.plainHttpEditTip,
                        style: UIs.text12Grey.copyWith(height: 1.5),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            // Inside the warning, not the next row of the form. Allowing
            // plain http *is* what the warning is about, and a switch below
            // the card would read as one more setting that happened to follow
            // it.
            Material(
              color: scheme.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(13),
              clipBehavior: Clip.hardEdge,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.monitorAllowInsecureHttp,
                            style: const TextStyle(fontSize: 14),
                          ),
                          Text(
                            l10n.monitorAllowInsecureHttpTip,
                            style: UIs.text12Grey,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 13),
                    _monitor.allowInsecure.listenVal(
                      (v) => SwitchX(
                        value: v,
                        onChanged: (val) {
                          _monitor.allowInsecure.value = val;
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The certificate accepted for an agent the system does not trust. Tapping
  /// reads the one it presents now; connecting asks too, so nothing has to be
  /// set here.
  Widget _buildMonitorCert() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _monitor.cert,
        _monitor.certListenable,
      ]),
      builder: (context, _) {
        final pinned = _monitor.pinnedCertForCurrentAddr;
        final has = pinned != null && pinned.isNotEmpty;
        return ListTile(
          leading: Icon(has ? Icons.verified_user : MingCute.certificate_line),
          title: Text('Monitor ${l10n.bmcCert}'),
          subtitle: has
              ? SelectableText(
                  'SHA-256: ${prettyCertFingerprint(pinned)}',
                  style: UIs.textGrey,
                )
              : Text(l10n.pveCertUnpinned, style: UIs.textGrey),
          trailing: has
              ? Btn.icon(
                  text: libL10n.delete,
                  icon: const Icon(Icons.delete_outline),
                  onTap: _monitor.clearCert,
                )
              : const Icon(Icons.keyboard_arrow_right),
          onTap: _onTapMonitorCert,
        ).cardx;
      },
    );
  }
}
