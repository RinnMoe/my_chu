import com.android.build.api.dsl.LibraryExtension
import com.android.build.api.variant.LibraryAndroidComponentsExtension
import org.gradle.kotlin.dsl.configure
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile

plugins {
    id("org.jetbrains.kotlin.android") apply false
}

// permission_handler 13（permission_handler_android 14.1.1）声明
// compileSdk = 37（Android 17，引用 ACCESS_LOCAL_NETWORK /
// Build.VERSION_CODES.CINNAMON_BUN），宿主 compileSdk 需同步到 37。
val projectCompileSdk = 37
val projectCompileSdkMinor = 0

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
    // :app depends on :shared, so neither may evaluate :app first: that would
    // close an evaluation cycle. Flutter plugin subprojects keep the ordering
    // they had before :shared existed.
    if (project.path != ":app" && project.path != ":shared") {
        project.evaluationDependsOn(":app")
    }
    // mapbox_maps_flutter 3.34.2 的构建脚本在 AGP >= 9 时不再应用
    // kotlin-android（假定 AGP 9 内置 Kotlin 开启），但宿主按 Flutter
    // migrator 要求以 android.builtInKotlin=false 走经典 KGP，其脚本中的
    // kotlin {} 扩展会缺失；这里代为应用，等上游兼容 builtInKotlin=false
    // 后可删除。
    if (project.name == "mapbox_maps_flutter_mobile") {
        plugins.apply("org.jetbrains.kotlin.android")
    }
    plugins.withId("com.android.library") {
        extensions.configure<LibraryExtension> {
            compileSdk = projectCompileSdk
            compileSdkMinor = projectCompileSdkMinor
        }
        extensions.configure<LibraryAndroidComponentsExtension> {
            finalizeDsl { dsl ->
                dsl.compileSdk = projectCompileSdk
                dsl.compileSdkMinor = projectCompileSdkMinor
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
