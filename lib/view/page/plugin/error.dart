import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_http_fetch.dart';
import 'package:server_box/core/plugin/plugin_web_preview.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Why the app, and not the person, turned [plugin] off.
String? pluginOffReason(ffi.PluginInfo plugin) =>
    switch ((plugin.revoked, plugin.tripped)) {
      (final reason?, _) => l10n.pluginRevoked(reason),
      (_, final tripped?) => formatPluginTripped(tripped),
      _ => null,
    };

/// How the plugin kept failing.
String formatPluginTripped(ffi.PluginTripped tripped) =>
    l10n.pluginTripped(switch (tripped.fault) {
      ffi.PluginFaultKind.trap => l10n.pluginFaultTrap,
      ffi.PluginFaultKind.cpu => l10n.pluginFaultCpu,
      ffi.PluginFaultKind.timeout => l10n.pluginFaultTimeout,
    });

/// Formats any plugin-related failure into a user-facing message, handling
/// typed [ffi.PluginBridgeError], [PluginCatalogException],
/// [PluginHttpFetchException], [PluginWebPreviewException], and transport/IO
/// failures centrally.
String formatPluginError(Object error) => switch (error) {
  ffi.PluginBridgeError() => formatPluginBridgeError(error),
  PluginCatalogDigestMismatchException() => l10n.pluginErrBadSignature,
  PluginCatalogInvalidException(:final detail) =>
    detail.isEmpty ? libL10n.fail : detail,
  PluginHttpFetcherClosedException() => l10n.pluginErrCancelled,
  PluginHttpInvalidUrlException(:final detail) =>
    detail.isEmpty ? libL10n.invalid : detail,
  PluginHttpStatusException(:final detail) =>
    detail.isEmpty ? libL10n.fail : detail,
  PluginWebPreviewSupersededException() => l10n.pluginErrCancelled,
  PluginWebPreviewBundleException(:final detail) =>
    l10n.pluginErrInvalidArchive(detail),
  TimeoutException() => l10n.pluginErrDeadlineExceeded,
  FileSystemException(:final message) =>
    l10n.pluginErrIo(message.isEmpty ? error.toString() : message),
  SocketException(:final message) =>
    l10n.pluginErrIo(message.isEmpty ? error.toString() : message),
  _ => error.toString(),
};

/// Logs [error] via [Loggers.app.warning] and displays a formatted error toast.
void showPluginErrorToast(
  Object error, [
  StackTrace? stackTrace,
  String? operation,
]) {
  if (error is! ffi.PluginBridgeError_Cancelled &&
      error is! PluginWebPreviewSupersededException) {
    final label = operation == null
        ? 'Plugin error'
        : 'Plugin $operation failed';
    Loggers.app.warning(label, error, stackTrace);
  }
  Toast.error(formatPluginError(error));
}

/// Formats a typed [ffi.PluginBridgeError] exhaustively without string matching.
String formatPluginBridgeError(ffi.PluginBridgeError error) => switch (error) {
  ffi.PluginBridgeError_NotInitialized() => l10n.pluginErrNotInitialized,
  ffi.PluginBridgeError_PackageTooLarge() => l10n.pluginErrPackageTooLarge,
  ffi.PluginBridgeError_InvalidArchive(:final detail) =>
    l10n.pluginErrInvalidArchive(detail),
  ffi.PluginBridgeError_UnsafePath(:final path) =>
    l10n.pluginErrUnsafePath(path),
  ffi.PluginBridgeError_DuplicateEntry(:final path) =>
    l10n.pluginErrDuplicateEntry(path),
  ffi.PluginBridgeError_MissingFile(:final name) =>
    l10n.pluginErrMissingFile(name),
  ffi.PluginBridgeError_InvalidManifest(:final detail) =>
    l10n.pluginErrInvalidManifest(detail),
  ffi.PluginBridgeError_UnsupportedKind(:final kind) =>
    l10n.pluginErrUnsupportedKind(kind),
  ffi.PluginBridgeError_UnsupportedApi(:final version) =>
    l10n.pluginErrUnsupportedApi(version.toString()),
  ffi.PluginBridgeError_HostVersion(:final current, :final min, :final max) =>
    min != null && (max == null || PluginCatalog.isUpdateAvailable(min, current))
        ? l10n.pluginErrHostTooOld(min)
        : l10n.pluginErrHostTooNew(max ?? current),
  ffi.PluginBridgeError_BadSignature() => l10n.pluginErrBadSignature,
  ffi.PluginBridgeError_ReservedPublisher() => l10n.pluginErrReservedPublisher,
  ffi.PluginBridgeError_PublisherChanged() => l10n.pluginErrPublisherChanged,
  ffi.PluginBridgeError_PublisherKeyChanged(:final publisher) =>
    l10n.pluginErrPublisherKeyChanged(publisher),
  ffi.PluginBridgeError_Revoked(:final reason) => l10n.pluginRevoked(reason),
  ffi.PluginBridgeError_IdMismatch(:final expected, :final actual) =>
    l10n.pluginErrIdMismatch(actual, expected),
  ffi.PluginBridgeError_CompileFailed(:final detail) =>
    l10n.pluginErrCompileFailed(detail),
  ffi.PluginBridgeError_NotFound(:final id) => l10n.pluginErrNotFound(id),
  ffi.PluginBridgeError_Disabled(:final id) => l10n.pluginErrDisabled(id),
  ffi.PluginBridgeError_UnknownMethod(:final method) =>
    l10n.pluginErrUnknownMethod(method),
  ffi.PluginBridgeError_InvalidArguments(:final detail) =>
    l10n.pluginErrInvalidArguments(detail),
  ffi.PluginBridgeError_PermissionDenied(:final permission) =>
    l10n.pluginErrPermissionDenied(permission),
  ffi.PluginBridgeError_AppError(:final code, :final message) =>
    code == PluginService.targetChangedErrorCode
        ? l10n.pluginDepsTargetChanged
        : (message.isEmpty ? code : '$code: $message'),
  ffi.PluginBridgeError_Trap(:final detail) => l10n.pluginErrTrap(detail),
  ffi.PluginBridgeError_DeadlineExceeded() => l10n.pluginErrDeadlineExceeded,
  ffi.PluginBridgeError_Cancelled() => l10n.pluginErrCancelled,
  ffi.PluginBridgeError_InvalidUiTree(:final detail) =>
    l10n.pluginErrInvalidUiTree(detail),
  ffi.PluginBridgeError_PermissionsChanged() =>
    l10n.pluginErrPermissionsChanged,
  ffi.PluginBridgeError_Superseded(:final id) => l10n.pluginErrSuperseded(id),
  ffi.PluginBridgeError_Io(:final detail) => l10n.pluginErrIo(detail),
};
