# SideScreen release R8 rules.
#
# Debug builds stay unminified (see build.gradle.kts); these rules only
# apply to the release buildType. Library AARs (AndroidX, CameraX, ML Kit,
# coroutines) ship their own consumer rules, so the keeps below cover only
# what this app itself relies on by name or by framework contract.

# --- Enum entry names are persisted state ---------------------------------
# ConnectionMode, InputMode and SgsrRenderer.Mode are stored in
# SharedPreferences via Enum.name and read back by fromName()/Mode.from().
# Obfuscating entry names would silently reset user preferences on upgrade.
-keepclassmembernames,includedescriptorclasses class * extends java.lang.Enum {
    <fields>;
}

# --- Activities are instantiated by the framework --------------------------
# MainActivity (launcher) and QRScannerActivity are declared in
# AndroidManifest.xml and created reflectively by Android; their no-arg
# constructors must survive shrinking/obfuscation.
-keep class com.sidescreen.app.MainActivity {
    <init>(...);
}
-keep class com.sidescreen.app.QRScannerActivity {
    <init>(...);
}

# --- Parcelable -------------------------------------------------------------
# No app class implements Parcelable today; keep the standard Creator
# contract so a future Parcelable does not break silently after minify.
-keepclassmembers class * implements android.os.Parcelable {
    public static final android.os.Parcelable$Creator *;
}

# --- CameraX / ML Kit --------------------------------------------------------
# QRScannerActivity resolves the CameraX camera provider reflectively and
# ML Kit locates its barcode detectors through its own registry. Both AARs
# carry consumer keep rules for their internals; these two keeps pin the
# public entry-point class names this app references by name.
-keep class androidx.camera.lifecycle.ProcessCameraProvider { *; }
-keep class com.google.mlkit.vision.barcode.BarcodeScanning { *; }

# --- GL / native-facing framework APIs -------------------------------------
# CflRenderer and SgsrRenderer call EGL14/GLES31 framework APIs directly
# (no JNI, no reflection over class names), so no keeps are required for
# them to survive R8; shader sources are string constants, not assets.

# --- Attributes ---------------------------------------------------------------
# Preserve generic signatures and inner-class/enclosing metadata used by
# kotlin-stdlib reflection-lite paths and exception reporting.
-keepattributes Signature,InnerClasses,EnclosingMethod
