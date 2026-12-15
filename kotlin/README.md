# ViaVeritas for Kotlin

`app.viaveritas:sdk`, the core and every feature in one artifact: Kotlin/JVM, Java 11 bytecode, so it runs on Android
and on servers. Its dependencies are kotlinx.serialization (JSON values are `JsonElement`) and kotlinx.coroutines.

### Install

It isn't on Maven Central yet: every [GitHub release](https://github.com/ViaVeritasApp/sdks/releases) carries it. The
simplest is `viaveritas-sdk-<version>-maven.zip`, a Maven repository: unzip it into the project (say `libs/maven`) and
Gradle reads it as it would Maven Central, dependencies included:

```kotlin
// settings.gradle.kts
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        maven { url = uri("libs/maven") }
    }
}
// the module's build.gradle.kts
dependencies {
    implementation("app.viaveritas:sdk:<version>")
}
```

Or the jar alone, `viaveritas-sdk-<version>.jar`, with its two dependencies named by hand (the versions are in its
`.pom`):

```kotlin
dependencies {
    implementation(files("libs/viaveritas-sdk-<version>.jar"))
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.12.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.11.0")
}
```

The client is in `app.viaveritas.core`, feature flags, remote config and A/B tests in `app.viaveritas.experiments`:

```kotlin
import app.viaveritas.core.ViaVeritas
import app.viaveritas.core.ViaVeritasOptions
import app.viaveritas.experiments.Experiments
```

## In an app (client key)

```kotlin
val client = ViaVeritas(
    "vvpk_live_…",
    ViaVeritasOptions(attributes = mapOf("app_version" to JsonPrimitive(BuildConfig.VERSION_NAME))),
)
val flags = Experiments(client)
lifecycleScope.launch { flags.ready() }                 // the first read, or 3 s with the values kept

flags.getBoolean("new-checkout", false)                 // the fallback when missing or of another type
flags.getString("button-label", "Buy")
flags.getInt("free-shipping-from", 50)
flags.onChange { keys -> render() }
flags.track("purchase", amount = 24.9)
flags.identify("u-42")
```

## On Android

Give the client the app's storage and lifecycle, so the device id and the values outlive a restart and events go out
when the app is put away (`androidx.lifecycle:lifecycle-process`):

```kotlin
class PreferencesStorage(context: Context) : KeyValueStorage {
    private val preferences = context.getSharedPreferences("viaveritas", Context.MODE_PRIVATE)
    override fun get(key: String) = preferences.getString(key, null)
    override fun set(key: String, value: String) = preferences.edit().putString(key, value).apply()
    override fun remove(key: String) = preferences.edit().remove(key).apply()
}

object ProcessLifecycle : Lifecycle {
    private fun observe(onStart: Boolean, listener: () -> Unit): () -> Unit {
        val observer = object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) { if (onStart) listener() }
            override fun onStop(owner: LifecycleOwner) { if (!onStart) listener() }
        }
        ProcessLifecycleOwner.get().lifecycle.addObserver(observer)
        return { ProcessLifecycleOwner.get().lifecycle.removeObserver(observer) }
    }
    override fun onForeground(listener: () -> Unit) = observe(true, listener)
    override fun onBackground(listener: () -> Unit) = observe(false, listener)
}

val client = ViaVeritas(
    "vvpk_live_…",
    ViaVeritasOptions(
        storage = PreferencesStorage(applicationContext),
        lifecycle = ProcessLifecycle,
        headers = mapOf("x-app-package" to packageName),   // what the key may be restricted to
        attributes = mapOf(
            "platform" to JsonPrimitive("android"),
            "os_version" to JsonPrimitive(Build.VERSION.RELEASE),
            "app_version" to JsonPrimitive(BuildConfig.VERSION_NAME),
        ),
    ),
)
```

## On a server (server key)

```kotlin
val flags = LocalExperiments(ViaVeritas(System.getenv("VIAVERITAS_SERVER_KEY")))
flags.ready()
val device = mapOf("device_id" to JsonPrimitive(deviceId), "country" to JsonPrimitive("GR"))
if (flags.getBoolean("new-checkout", false, device)) { /* … */ }
flags.track(device, "purchase", amount = 24.9)
```

The `device_id` must be an id your server issued or authenticated, never one a request makes up: every new one counts
toward the organization's monthly devices. A context without a `device_id` of 1 to 255 characters still gets its
values, but nothing is counted, reported or tracked for it. A `user_id` goes into events only when it is 1 to 255
characters.

## Events

Events are checked against what the API takes before they are queued. One without a `device_id` of 1 to 255
characters, one that can't be written as JSON (a NaN or an infinite number) or one over 32 KB is dropped and logged.
`track` keeps the first 50 properties whose name is 1 to 64 characters and whose value is text of at most 1024
characters, a finite number, yes or no, or null; it leaves out the others.

A route holds at most 1000 events and 1 MB. When it is full, the new event is dropped and the events already waiting
stay. A batch the API refuses as malformed is split until the one bad event is dropped alone.

`client.shutdown()` sends what waits; `close()` stops at once and keeps it for the next start.

```sh
./gradlew test    # JDK 17; the shared test vectors included
```
