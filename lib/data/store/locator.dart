import 'package:get_it/get_it.dart';

/// Shared service locator instance for stores and services.
///
/// Kept in a leaf module so individual stores can access [getIt] without
/// importing `stores.dart` (the barrel that imports every store).
final GetIt getIt = GetIt.instance;
