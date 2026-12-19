import org.gradle.api.initialization.resolve.RepositoriesMode
import org.gradle.authentication.http.BasicAuthentication

pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.21" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.4.21" apply false
    // RIN-23 M0.1: single :shared KMP module, Android target only.
    id("org.jetbrains.kotlin.multiplatform") version "2.4.21" apply false
    id("com.android.kotlin.multiplatform.library") version "9.3.1" apply false
    // Compose Multiplatform for :shared-ui (Android target only).
    id("org.jetbrains.compose") version "1.12.2" apply false
}

val flutterStorageBaseUrl =
    System.getenv("FLUTTER_STORAGE_BASE_URL") ?: "https://storage.googleapis.com"
val flutterEngineRepository = run {
    val properties = java.util.Properties()
    file("local.properties").inputStream().use { properties.load(it) }
    val sdkPath = properties.getProperty("flutter.sdk")
    val realm =
        sdkPath
            ?.let { java.io.File(it, "bin/cache/engine.realm") }
            ?.takeIf { it.isFile }
            ?.readText()
            ?.trim()
            .orEmpty()
    "$flutterStorageBaseUrl/${if (realm.isEmpty()) "" else "$realm/"}download.flutter.io"
}

val adaptiveGlassPilotEnabled =
    providers.gradleProperty("MYCHU_ADAPTIVEGLASS_PILOT").orNull?.trim() == "true"
val adaptiveGlassProductionEnabled =
    providers.gradleProperty("MYCHU_ADAPTIVEGLASS_PRODUCTION").orNull?.trim() == "true"
val adaptiveGlassMavenDir =
    providers.gradleProperty("MYCHU_ADAPTIVEGLASS_MAVEN_DIR").orNull?.trim().orEmpty()
val adaptiveGlassMavenUrl =
    providers.gradleProperty("MYCHU_ADAPTIVEGLASS_MAVEN_URL").orNull?.trim().orEmpty()

require(!(adaptiveGlassPilotEnabled && adaptiveGlassProductionEnabled)) {
    "MYCHU_ADAPTIVEGLASS_PILOT and MYCHU_ADAPTIVEGLASS_PRODUCTION are mutually exclusive."
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.PREFER_SETTINGS)
    repositories {
        if (adaptiveGlassPilotEnabled || adaptiveGlassProductionEnabled) {
            require(adaptiveGlassMavenDir.isEmpty() || adaptiveGlassMavenUrl.isEmpty()) {
                "Set only one of MYCHU_ADAPTIVEGLASS_MAVEN_DIR or MYCHU_ADAPTIVEGLASS_MAVEN_URL."
            }
            val useHttpsRepository = adaptiveGlassMavenUrl.isNotEmpty()
            if (useHttpsRepository) {
                val repositoryUri = runCatching { uri(adaptiveGlassMavenUrl) }.getOrNull()
                require(
                    repositoryUri != null &&
                        repositoryUri.scheme == "https" &&
                        !repositoryUri.host.isNullOrBlank() &&
                        repositoryUri.userInfo == null &&
                        repositoryUri.query == null &&
                        repositoryUri.fragment == null,
                ) {
                    "MYCHU_ADAPTIVEGLASS_MAVEN_URL must be an HTTPS Maven root without credentials, query, or fragment."
                }
                exclusiveContent {
                    forRepository {
                        maven {
                            name = "AdaptiveGlassHttps"
                            url = repositoryUri
                        }
                    }
                    filter {
                        includeGroup("moe.rinn.adaptiveglass")
                    }
                }
            } else {
                require(adaptiveGlassMavenDir.isNotEmpty()) {
                    "Set MYCHU_ADAPTIVEGLASS_MAVEN_URL (HTTPS) or MYCHU_ADAPTIVEGLASS_MAVEN_DIR " +
                        "when AdaptiveGlass is enabled."
                }
                val mavenDir = file(adaptiveGlassMavenDir)
                require(mavenDir.isDirectory) {
                    "MYCHU_ADAPTIVEGLASS_MAVEN_DIR does not exist: ${mavenDir.absolutePath}"
                }
                exclusiveContent {
                    forRepository {
                        maven {
                            name = "AdaptiveGlassOffline"
                            url = mavenDir.toURI()
                        }
                    }
                    filter {
                        includeGroup("moe.rinn.adaptiveglass")
                    }
                }
            }
        }
        google()
        mavenCentral()
        maven(url = "https://maven.aliyun.com/repository/public")
        maven(url = flutterEngineRepository)
        maven {
            url = uri("https://api.mapbox.com/downloads/v2/releases/maven")
            credentials {
                username = "mapbox"
                password =
                    providers.gradleProperty("MAPBOX_DOWNLOADS_TOKEN").orNull
                        ?: System.getenv("MAPBOX_DOWNLOADS_TOKEN").orEmpty()
            }
            authentication {
                create<BasicAuthentication>("basic")
            }
            content {
                includeGroupByRegex("com\\.mapbox(\\..*)?")
            }
        }
        exclusiveContent {
            forRepository {
                maven {
                    url = uri("https://jitpack.io")
                }
            }
            filter {
                includeGroup("com.github.getActivity")
                includeGroup("com.github.Chiu-xaH.DiffUpdater")
            }
        }
    }
}

include(":app")
include(":shared")
include(":shared-ui")
