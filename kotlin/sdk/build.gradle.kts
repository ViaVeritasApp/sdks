import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm")
    `maven-publish`
}

version = providers.gradleProperty("VERSION_NAME").get()

kotlin {
    jvmToolchain(17)
    explicitApi()
    // Java 11 bytecode: what Android and older servers run.
    compilerOptions.jvmTarget.set(JvmTarget.JVM_11)
}

java {
    targetCompatibility = JavaVersion.VERSION_11
    withSourcesJar()
    withJavadocJar()
}

dependencies {
    api(libs.serialization.json)
    api(libs.coroutines.core)
    testImplementation(kotlin("test"))
}

tasks.test {
    useJUnitPlatform()
    systemProperty("viaveritas.vectors", rootProject.file("../spec/test-vectors/experiments.json").absolutePath)
}

// The artifacts as Maven would serve them (jar, sources, javadoc, pom), in build/release: what release-kotlin.yml attaches
// to the GitHub release (`publishAllPublicationsToReleaseRepository`). No registry yet: Maven Central comes later.
publishing {
    publications {
        create<MavenPublication>("release") {
            from(components["java"])
            groupId = "app.viaveritas"
            artifactId = "sdk"
            pom {
                name.set("ViaVeritas SDK")
                description.set("ViaVeritas for apps in one artifact: the app's connection (its key, the device's id, storage, a queue of events), feature flags, remote config and A/B tests.")
                url.set("https://github.com/ViaVeritasApp/sdks")
                inceptionYear.set("2026")
                licenses {
                    license {
                        name.set("MIT License")
                        url.set("https://opensource.org/licenses/MIT")
                    }
                }
                scm {
                    url.set("https://github.com/ViaVeritasApp/sdks")
                }
            }
        }
    }
    repositories {
        maven {
            name = "release"
            url = uri(layout.buildDirectory.dir("release"))
        }
    }
}

// The version and channel a request names and its default API: from gradle.properties, which a release's tag stamps.
val generateBuildInfo by tasks.registering {
    val version = project.version.toString()
    val channel = providers.gradleProperty("viaveritasChannel").get()
    val output = layout.buildDirectory.dir("generated/buildinfo")
    inputs.property("version", version)
    inputs.property("channel", channel)
    outputs.dir(output)
    doLast {
        val file = output.get().file("app/viaveritas/core/BuildInfo.kt").asFile
        file.parentFile.mkdirs()
        file.writeText(
            """
            |package app.viaveritas.core
            |
            |internal object BuildInfo {
            |    const val VERSION: String = "$version"
            |    const val CHANNEL: String = "$channel"
            |}
            |""".trimMargin()
        )
    }
}

kotlin.sourceSets.main {
    kotlin.srcDir(generateBuildInfo)
}
