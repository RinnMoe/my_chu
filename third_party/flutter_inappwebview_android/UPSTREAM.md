# flutter_inappwebview_android 1.1.3

MyCHU vendors the Android implementation from the [pub.dev archive](https://pub.dev/api/archives/flutter_inappwebview_android-1.1.3.tar.gz)
under [Apache-2.0](LICENSE). The archive contains no separate NOTICE file.
Keep the original license and source attribution when redistributing it.

Archive SHA-256
`62557c15a5c2db5d195cb3892aab74fcaec266d7b86d59a6f0027abd672cddba`

To reproduce, verify the archive digest, extract only `LICENSE`, `pubspec.yaml`,
`lib/` and `android/` into an empty directory, and retain their original bytes.
MyCHU adds this provenance file and a local `.gitignore` to keep both Gradle scripts
trackable in the public repository. It prepends the following change notice to
`android/build.gradle` followed by one LF.

```groovy
// MyCHU changed both default ProGuard files for AGP 9. See ../UPSTREAM.md.
```

In both `buildTypes.debug` and `buildTypes.release`, apply this exact replacement
once per block. AGP 9 rejects the old default even during Debug configuration.

```diff
-            proguardFiles getDefaultProguardFile('proguard-android.txt'), 'proguard-rules.pro'
+            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'
```

Patched `android/build.gradle` SHA-256
`b86e161d66d898473c64a9a022b5819bb4e4383680eb70fbd544432cef5912a6`

Remove this copy, the root dependency override, the snapshot allowlist entry
and the source byte-preservation attributes when a compatible stable release
supports AGP 9. Regenerate the lockfile and verify both repositories, including
minified WebView callbacks, authentication and file selection.
