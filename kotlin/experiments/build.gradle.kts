import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm")
    id("com.vanniktech.maven.publish")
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
}

dependencies {
    api(project(":core"))
    testImplementation(kotlin("test"))
}

tasks.test {
    useJUnitPlatform()
    systemProperty("viaveritas.vectors", rootProject.file("../spec/test-vectors/experiments.json").absolutePath)
}

mavenPublishing {
    publishToMavenCentral(automaticRelease = true)
    // Signed in the release workflow (ORG_GRADLE_PROJECT_signingInMemoryKey); a local publish isn't.
    if (providers.gradleProperty("signingInMemoryKey").isPresent) signAllPublications()
    coordinates("app.viaveritas", "experiments", version.toString())
    pom {
        name.set("ViaVeritas Experiments")
        description.set("Feature flags, remote config and A/B tests for apps on ViaVeritas: values for a device with a client key, local evaluation on a server with a server key.")
        inceptionYear.set("2026")
    }
}
