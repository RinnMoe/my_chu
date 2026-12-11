import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile

// RIN-23 / M0.1: minimal Kotlin Multiplatform module.
// Only the Android target exists; commonMain stays pure Kotlin so a later
// target can be added without touching this file's common declarations.
plugins {
    id("org.jetbrains.kotlin.multiplatform")
    id("com.android.kotlin.multiplatform.library")
}

kotlin {
    androidLibrary {
        namespace = "moe.rinn.mychu.shared"
        compileSdk = 36
        minSdk = 24

        // Host (JVM) unit tests run the commonTest suite on the build machine.
        withHostTestBuilder {}
    }

    sourceSets {
        commonMain.dependencies {
            // The shared API exposes LocalDate and LocalDateTime.
            api("org.jetbrains.kotlinx:kotlinx-datetime:0.7.1")
            api("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.10.2")
            implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.9.0")
        }
        commonTest.dependencies {
            implementation(kotlin("test"))
        }
    }
}

// Match the host app and the Flutter plugin subprojects.
tasks.withType<KotlinJvmCompile>().configureEach {
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}
