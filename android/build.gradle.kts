import com.android.build.api.dsl.LibraryExtension
import com.android.build.api.variant.LibraryAndroidComponentsExtension
import org.gradle.kotlin.dsl.configure
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile

plugins {
    id("org.jetbrains.kotlin.android") apply false
}

val projectCompileSdk = 36

allprojects {
    repositories {
        google()
        mavenCentral()
        maven(url = "https://maven.aliyun.com/repository/public")
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)

    // Flutter plugins declare a mix of Kotlin targets. Keep every Android
    // subproject aligned with the host app and the JBR 21 compiler.
    tasks.withType<KotlinJvmCompile>().configureEach {
        compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
    }
}
subprojects {
    // :app depends on :shared and :shared-ui, so none of them may evaluate :app
    // first: that would close an evaluation cycle. Flutter plugin subprojects
    // keep the ordering they had before KMP modules existed.
    if (project.path != ":app" && project.path != ":shared" && project.path != ":shared-ui") {
        project.evaluationDependsOn(":app")
    }
    plugins.withId("com.android.library") {
        extensions.configure<LibraryExtension> {
            compileSdk = projectCompileSdk
        }
        extensions.configure<LibraryAndroidComponentsExtension> {
            // Mapbox 2.28.3 skips KGP on AGP 9 even when built-in Kotlin is off.
            // Remove when upstream checks the flag or we enable built-in Kotlin.
            if (project.path == ":mapbox_maps_flutter" &&
                pluginVersion.major == 9 &&
                project.providers.gradleProperty("android.builtInKotlin").orNull == "false" &&
                !project.pluginManager.hasPlugin("org.jetbrains.kotlin.android") &&
                !project.pluginManager.hasPlugin("kotlin-android")
            ) {
                project.pluginManager.apply("org.jetbrains.kotlin.android")
            }
            finalizeDsl { dsl ->
                dsl.compileSdk = projectCompileSdk
                dsl.compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
