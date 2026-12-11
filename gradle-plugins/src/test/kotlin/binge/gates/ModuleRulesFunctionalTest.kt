package binge.gates

import org.gradle.testkit.runner.GradleRunner
import org.gradle.testkit.runner.internal.PluginUnderTestMetadataReading
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File

/** Applies `binge.gates.module-rules` by id to a multi-project build and runs `check`. */
class ModuleRulesFunctionalTest {
    @TempDir
    lateinit var root: File

    private fun write(
        path: String,
        text: String,
    ) {
        File(root, path).apply {
            parentFile.mkdirs()
            writeText(text)
        }
    }

    /** A local Maven repository with one empty library per coordinate, so no network is needed. */
    private fun library(
        group: String,
        name: String,
        vararg requires: String,
    ) {
        val dir = "repo/${group.replace('.', '/')}/$name/1.0"
        val deps =
            requires.joinToString("") {
                val (g, n) = it.split(":")
                "<dependency><groupId>$g</groupId><artifactId>$n</artifactId><version>1.0</version></dependency>"
            }
        write("$dir/$name-1.0.pom", "<project><modelVersion>4.0.0</modelVersion><groupId>$group</groupId><artifactId>$name</artifactId><version>1.0</version><dependencies>$deps</dependencies></project>")
        File(root, "$dir/$name-1.0.jar").writeBytes(ByteArray(0))
    }

    private fun build(
        rules: String,
        modules: Map<String, String>,
    ) {
        write("settings.gradle.kts", "rootProject.name = \"sample\"\ninclude(${modules.keys.joinToString { "\"$it\"" }})\n")
        write(
            "build.gradle.kts",
            """
            plugins { id("binge.gates.module-rules") }
            allprojects { repositories { maven { url = uri("${File(root, "repo").toURI()}") } } }
            subprojects { apply(plugin = "java-library") }
            $rules
            """.trimIndent(),
        )
        modules.forEach { (path, deps) -> write("${path.replace(':', '/')}/build.gradle.kts", deps) }
        write("gradle.properties", "org.gradle.jvmargs=-Xmx1g -XX:MaxMetaspaceSize=1g\n")
    }

    private val layers =
        """
        moduleRules {
            kind("contracts") { projects(":contracts") }
            kind("data") {
                projects(":data")
                mayDependOn("contracts")
                forbid("com.acme.ui:*", "com.acme.di:injector")
            }
            kind("app") { projects(":app"); mayDependOn("data", "contracts") }
        }
        """.trimIndent()

    private fun runner(vararg args: String): GradleRunner =
        GradleRunner
            .create()
            .withProjectDir(root)
            .withPluginClasspath(PluginUnderTestMetadataReading.readImplementationClasspath())
            .withArguments(*args, "--stacktrace")

    @Test
    fun `a layered build passes check`() {
        library("com.acme.ui", "widgets")
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to """dependencies { api(project(":contracts")) }""",
                "app" to """dependencies { implementation(project(":data")); implementation("com.acme.ui:widgets:1.0") }""",
            ),
        )

        runner("check").build()
    }

    @Test
    fun `a banned library and a forbidden project reached only through test configurations pass check`() {
        library("com.acme.ui", "widgets")
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to """dependencies { testImplementation("com.acme.ui:widgets:1.0"); testImplementation(project(":app")) }""",
                "app" to "",
            ),
        )

        runner("check").build()
    }

    @Test
    fun `a forbidden project edge fails check and names the module and the kinds it may use`() {
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to """dependencies { implementation(project(":app")) }""",
                "app" to "",
            ),
        )

        val out = runner("check").buildAndFail().output

        assertTrue(out.contains(":data (data) depends on :app (app)"), out)
        assertTrue(out.contains("A data module may depend on: contracts, data."), out)
    }

    @Test
    fun `a banned library fails check when it arrives through another library, and says which`() {
        library("com.acme.ui", "widgets")
        library("com.acme.net", "client", "com.acme.ui:widgets")
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to """dependencies { api(project(":contracts")); implementation("com.acme.net:client:1.0") }""",
                "app" to "",
            ),
        )

        val out = runner("check").buildAndFail().output

        assertTrue(out.contains(":data (data) sees com.acme.ui:widgets, through com.acme.net:client:1.0"), out)
    }

    @Test
    fun `a JVM module's test classpath is not held to its kind`() {
        library("com.acme.ui", "widgets")
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to
                    """
                    dependencies {
                        api(project(":contracts"))
                        testImplementation(project(":app"))
                        testImplementation("com.acme.ui:widgets:1.0")
                    }
                    """.trimIndent(),
                "app" to "",
            ),
        )

        runner("check").build()
    }

    @Test
    fun `settings work in a root script that applies a plugin with resolvable configurations`() {
        write("settings.gradle.kts", "rootProject.name = \"sample\"\ninclude(\"data\", \"tools\")\n")
        write(
            "build.gradle.kts",
            """
            plugins {
                id("binge.gates.module-rules")
                `java-library`
            }
            moduleRules {
                ignoreProjects.add(":tools")
                kind("data") { projects(":data") }
            }
            subprojects { apply(plugin = "java-library") }
            """.trimIndent(),
        )
        write("data/build.gradle.kts", "")
        write("tools/build.gradle.kts", "dependencies { implementation(project(\":data\")) }")
        write("gradle.properties", "org.gradle.jvmargs=-Xmx1g -XX:MaxMetaspaceSize=1g\n")

        runner("check").build()
    }

    @Test
    fun `adding to a list keeps the built-in entries, so the root and the test classpaths stay out`() {
        library("com.acme.ui", "widgets")
        build(
            """
            moduleRules {
                ignoreProjects.add(":tools")
                excludeConfigurations.add("noSuchClasspath*")
                kind("data") { projects(":data"); forbid("com.acme.ui:*") }
            }
            """.trimIndent(),
            mapOf(
                "data" to """dependencies { testImplementation("com.acme.ui:widgets:1.0") }""",
                "tools" to "",
            ),
        )

        runner("check").build()
    }

    /** An included build that provides `com.acme.ui:widgets`, substituted for the module the app asks for. */
    private fun includedBuild(rules: String) {
        write(
            "settings.gradle.kts",
            """
            rootProject.name = "sample"
            include("data")
            includeBuild("shared") {
                dependencySubstitution { substitute(module("com.acme.ui:widgets")).using(project(":")) }
            }
            """.trimIndent(),
        )
        write("shared/settings.gradle.kts", "rootProject.name = \"widgets\"\n")
        write("shared/build.gradle.kts", "plugins { `java-library` }\ngroup = \"com.acme.ui\"\nversion = \"1.0\"\n")
        write(
            "build.gradle.kts",
            """
            plugins { id("binge.gates.module-rules") }
            subprojects { apply(plugin = "java-library") }
            $rules
            """.trimIndent(),
        )
        write("data/build.gradle.kts", """dependencies { implementation("com.acme.ui:widgets:1.0") }""")
        write("gradle.properties", "org.gradle.jvmargs=-Xmx1g -XX:MaxMetaspaceSize=1g\n")
    }

    @Test
    fun `a library substituted from an included build is held to forbid by its coordinates`() {
        includedBuild("""moduleRules { kind("data") { projects(":data"); forbid("com.acme.ui:*") } }""")

        val out = runner("check").buildAndFail().output

        assertTrue(out.contains(":data (data) sees com.acme.ui:widgets"), out)
    }

    @Test
    fun `an included build's project path is not read as a project of this build`() {
        includedBuild("""moduleRules { kind("data") { projects(":data") } }""")

        runner("check").build()
    }

    @Test
    fun `a library substituted from an included build is held to forbid by the module that was asked for`() {
        includedBuild("""moduleRules { kind("data") { projects(":data"); forbid("com.acme.ui:widgets") } }""")

        val out = runner("check").buildAndFail().output

        assertTrue(out.contains("sees com.acme.ui:widgets, through com.acme.ui:widgets:1.0"), out)
    }

    @Test
    fun `a consumer build included from a parent composite is still checked against its own project edges`() {
        write("settings.gradle.kts", "rootProject.name = \"parent\"\nincludeBuild(\"consumer\")\n")
        write(
            "build.gradle.kts",
            """tasks.register("checkConsumer") { dependsOn(gradle.includedBuild("consumer").task(":check")) }""",
        )
        write("consumer/settings.gradle.kts", "rootProject.name = \"consumer\"\ninclude(\"contracts\", \"data\", \"app\")\n")
        write(
            "consumer/build.gradle.kts",
            """
            plugins { id("binge.gates.module-rules") }
            subprojects { apply(plugin = "java-library") }
            $layers
            """.trimIndent(),
        )
        write("consumer/contracts/build.gradle.kts", "")
        write("consumer/data/build.gradle.kts", """dependencies { implementation(project(":app")) }""")
        write("consumer/app/build.gradle.kts", "")
        write("gradle.properties", "org.gradle.jvmargs=-Xmx1g -XX:MaxMetaspaceSize=1g\n")

        val out = runner("checkConsumer").buildAndFail().output

        assertTrue(out.contains(":data (data) depends on :app (app)"), out)
    }

    @Test
    fun `a project in no kind fails check`() {
        build(
            layers,
            mapOf("contracts" to "", "data" to "", "app" to "", "tools" to ""),
        )

        val out = runner("check").buildAndFail().output

        assertTrue(out.contains(":tools is in no kind"), out)
    }

    @Test
    fun `it runs with the configuration cache on, and again from the cache`() {
        library("com.acme.ui", "widgets")
        build(
            layers,
            mapOf(
                "contracts" to "",
                "data" to """dependencies { api(project(":contracts")) }""",
                "app" to """dependencies { implementation(project(":data")) }""",
            ),
        )

        runner("check", "--configuration-cache").build()
        val again = runner("check", "--configuration-cache").build().output

        assertTrue(again.contains("Reusing configuration cache"), again)
    }

    /** A build with an Android application module, which has the per-variant classpaths another project must not resolve. */
    private fun androidBuild(appDependencies: String) {
        val sdk =
            checkNotNull(System.getenv("ANDROID_HOME") ?: System.getenv("ANDROID_SDK_ROOT")) {
                "This test needs an Android SDK: set ANDROID_HOME."
            }
        write("settings.gradle.kts", "rootProject.name = \"sample\"\ninclude(\"contracts\", \"data\", \"app\")\n")
        write(
            "build.gradle.kts",
            """
            plugins { id("binge.gates.module-rules") }
            allprojects {
                repositories {
                    maven { url = uri("${File(root, "repo").toURI()}") }
                    maven("https://maven-central.storage-download.googleapis.com/maven2/")
                    google()
                    mavenCentral()
                }
            }
            $layers
            """.trimIndent(),
        )
        write("contracts/build.gradle.kts", "plugins { `java-library` }")
        write("data/build.gradle.kts", "plugins { `java-library` }\ndependencies { api(project(\":contracts\")) }")
        write(
            "app/build.gradle.kts",
            """
            plugins { id("com.android.application") }
            android {
                namespace = "sample"
                compileSdk = 37
                defaultConfig { applicationId = "sample.app"; minSdk = 26 }
            }
            dependencies { $appDependencies }
            """.trimIndent(),
        )
        write("app/src/main/AndroidManifest.xml", "<manifest />\n")
        write("local.properties", "sdk.dir=${File(sdk).invariantSeparatorsPath}\n")
        write("gradle.properties", "org.gradle.jvmargs=-Xmx1g -XX:MaxMetaspaceSize=1g\nandroid.useAndroidX=true\n")
    }

    private fun androidRunner(vararg args: String): GradleRunner =
        GradleRunner
            .create()
            .withProjectDir(root)
            .withPluginClasspath(
                PluginUnderTestMetadataReading.readImplementationClasspath() +
                    System.getProperty("testKitAndroid").split(File.pathSeparator).map(::File),
            ).withArguments(*args, "--parallel", "--configuration-cache", "--stacktrace")

    @Test
    fun `an Android application module passes in a parallel build with the configuration cache`() {
        library("com.acme.ui", "widgets")
        androidBuild("""implementation(project(":data")); implementation("com.acme.ui:widgets:1.0")""")

        val out = androidRunner("checkModuleRules").build().output

        assertFalse(out.contains("without an exclusive lock"), out)
    }

    @Test
    fun `an Android application module's violation fails in a parallel build with the same message`() {
        library("com.acme.ui", "widgets")
        androidBuild("""implementation(project(":data"))""")
        write("build.gradle.kts", File(root, "build.gradle.kts").readText().replace("""mayDependOn("data", "contracts")""", """mayDependOn("contracts")"""))

        val out = androidRunner("checkModuleRules").buildAndFail().output

        assertTrue(out.contains(":app (app) depends on :data (data)"), out)
        assertTrue(out.contains("A app module may depend on: app, contracts."), out)
        assertFalse(out.contains("without an exclusive lock"), out)
    }
}
