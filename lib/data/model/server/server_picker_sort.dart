import 'package:fl_lib/fl_lib.dart';

/// How a server picker orders its list.
///
/// Stored by [name] under `sshPageSortBy` / `filePageSortBy` /
/// `remoteDesktopSortBy`; legacy `Enum.index` integers from older builds
/// (0 = `name`, 1 = `added`) are still accepted on read.
enum ServerPickerSortField {
  manual,
  name,
  added;

  /// Whether reversing this field produces a distinct order.
  ///
  /// [manual] follows the user's arranged `serverOrder` (matching
  /// `ServerSortField.manual` on the status tab) and is therefore
  /// non-directional.
  bool get directional => this != manual;

  static ServerPickerSortField? tryFromName(Object? raw) => raw is String
      ? values.firstWhereOrNull((field) => field.name == raw)
      : null;

  static ServerPickerSortField fromStored(Object? stored) => switch (stored) {
    final String raw =>
      values.firstWhereOrNull((field) => field.name == raw) ?? manual,
    // TODO(migration): remove once no device syncs legacy int indices
    // (0 was `name`, 1 was `added`).
    0 => name,
    1 => added,
    _ => manual,
  };
}
