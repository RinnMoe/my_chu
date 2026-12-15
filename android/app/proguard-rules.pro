# ONNX Runtime resolves these Java classes from JNI during inference. Flutter's
# Android Gradle plugin enables R8 for release builds by default.
-keep class ai.onnxruntime.** { *; }

# Room 2.2.5 keeps the generated class name but reflects on its no-arg
# constructor at WorkManager startup. R8 can otherwise remove that constructor.
-keepclassmembers class androidx.work.impl.WorkDatabase_Impl {
    public <init>();
}
