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
            // RIN-31 S1: Debug weather pilot only; core carries no logging/auth/retry plugin.
            implementation("io.ktor:ktor-client-core:3.2.5")
        }
        androidMain.dependencies {
            // Explicit Android engine; never rely on automatic engine discovery.
            implementation("io.ktor:ktor-client-okhttp:3.2.5")
        }
        commonTest.dependencies {
            implementation(kotlin("test"))
        }
        getByName("androidHostTest").dependencies {
            // Test-only engine for the transport's bounded streaming response.
            implementation("io.ktor:ktor-client-mock:3.2.5")
            // Test-only self-signed fixture certificate for the real OkHttp TLS failure path.
            implementation("com.squareup.okhttp3:okhttp-tls:4.12.0")
        }
    }
}

// Match the host app and the Flutter plugin subprojects.
tasks.withType<KotlinJvmCompile>().configureEach {
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}
