# TODO: verify whether R8 still needs this keep rule on a release APK build before deleting.
-keep class io.flutter.util.PathUtils { *; }

# Keep JNI entry class and native method name matched by `libsbm_ffi.so`.
-keep,includedescriptorclasses class tech.lolli.toolbox.linux.NativeFs {
    native <methods>;
}
