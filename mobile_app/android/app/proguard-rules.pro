# R8 rules for the Play bundle (see build.gradle.kts).
#
# Flutter's Gradle plugin adds the rules for the engine, and the plugins that
# need their own ship them inside the plugin (flutter_inappwebview,
# mobile_scanner, jni, flutter_plugin_android_lifecycle), as do the Firebase,
# ML Kit and AndroidX libraries. The other plugins' documentation asks for none.

# Keep line numbers so a Java/Kotlin crash can be read back with mapping.txt.
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile
