import groovy.json.JsonSlurper
import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile

// RIN-29 / T1-T3: Compose Multiplatform shared UI module (Android target only).
// commonMain stays platform-independent (no Android or Flutter APIs) and
// consumes :shared without any reverse dependency.
plugins {
    id("org.jetbrains.kotlin.multiplatform")
    id("com.android.kotlin.multiplatform.library")
    id("org.jetbrains.compose")
    id("org.jetbrains.kotlin.plugin.compose")
}

val openSourceCatalogInput = rootProject.file("../assets/data/open_source/catalog.json")
val openSourceCatalogOutputDir = layout.buildDirectory.dir("generated/source/openSourceCatalog/commonMain/kotlin")

val generateOpenSourceCatalog by tasks.registering {
    inputs.file(openSourceCatalogInput)
    outputs.dir(openSourceCatalogOutputDir)

    doLast {
        if (!openSourceCatalogInput.isFile) {
            throw GradleException("Missing open-source catalog JSON: ${openSourceCatalogInput.absolutePath}")
        }
        @Suppress("UNCHECKED_CAST")
        val catalog = JsonSlurper().parse(openSourceCatalogInput, "UTF-8") as Map<String, Any?>
        fun ktString(raw: Any?): String = buildString {
            append('"')
            for (ch in (raw?.toString() ?: "")) {
                when (ch) {
                    '\\' -> append("\\\\")
                    '"' -> append("\\\"")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    '$' -> append("\\$")
                    else -> append(ch)
                }
            }
            append('"')
        }
        val repoUrl = ktString(catalog["repositoryUrl"])
        val licenseSummary = ktString(catalog["licenseSummary"])
        @Suppress("UNCHECKED_CAST")
        val ackList = catalog["acknowledgements"] as List<Map<String, Any?>>
        @Suppress("UNCHECKED_CAST")
        val highlighted = catalog["highlightedDependency"] as Map<String, Any?>
        @Suppress("UNCHECKED_CAST")
        val deps = catalog["dependencies"] as List<Map<String, Any?>>

        val outFile = openSourceCatalogOutputDir.get()
            .file("moe/rinn/mychu/sharedui/opensource/GeneratedOpenSourceCatalog.kt")
            .asFile
        outFile.parentFile.mkdirs()
        outFile.writeText(
            buildString {
                appendLine("// Generated from assets/data/open_source/catalog.json by :shared-ui:generateOpenSourceCatalog.")
                appendLine("// Do not edit manually.")
                appendLine("package moe.rinn.mychu.sharedui.opensource")
                appendLine()
                appendLine("internal object GeneratedOpenSourceCatalog {")
                appendLine("    fun defaultState(): OpenSourceUiState = OpenSourceUiState(")
                appendLine("        licenseSummary = $licenseSummary,")
                appendLine("        repositoryUrl = $repoUrl,")
                appendLine("        acknowledgements = listOf(")
                for (ack in ackList) {
                    appendLine("            OpenSourceLinkItem(")
                    appendLine("                id = ${ktString(ack["id"])},")
                    appendLine("                title = ${ktString(ack["title"])},")
                    appendLine("                url = ${ktString(ack["url"])},")
                    appendLine("            ),")
                }
                appendLine("        ),")
                appendLine("        highlightedDependency = OpenSourceLinkItem(")
                appendLine("            id = ${ktString(highlighted["id"])},")
                appendLine("            title = ${ktString(highlighted["title"])},")
                appendLine("            subtitle = ${ktString(highlighted["subtitle"])},")
                appendLine("            url = ${ktString(highlighted["url"])},")
                appendLine("        ),")
                appendLine("        dependencies = listOf(")
                for (dep in deps) {
                    appendLine("            OpenSourceDependencyItem(${ktString(dep["name"])}, ${ktString(dep["purpose"])}),")
                }
                appendLine("        ),")
                appendLine("    )")
                appendLine("}")
            },
            Charsets.UTF_8,
        )
    }
}

kotlin {
    androidLibrary {
        namespace = "moe.rinn.mychu.sharedui"
        compileSdk = 36
        minSdk = 24
        androidResources.enable = true

        // Host (JVM) unit tests run commonTest on the build machine.
        withHostTestBuilder {}
    }

    sourceSets {
        commonMain {
            kotlin.srcDir(generateOpenSourceCatalog)
            dependencies {
                implementation(project(":shared"))
                api("org.jetbrains.compose.runtime:runtime:1.11.1")
                api("org.jetbrains.compose.foundation:foundation:1.11.1")
                api("org.jetbrains.compose.ui:ui:1.11.1")
                api("org.jetbrains.compose.material3:material3:1.9.0")
                implementation("org.jetbrains.compose.components:components-resources:1.11.1")
            }
        }
        commonTest.dependencies {
            implementation(kotlin("test"))
        }
    }
}

compose.resources {
    packageOfResClass = "moe.rinn.mychu.sharedui.resources"
}

// Match :app, :shared, and Flutter plugin subprojects.
tasks.withType<KotlinJvmCompile>().configureEach {
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}
