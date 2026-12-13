import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    `kotlin-dsl`
}

group = "binge.gates"

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget = JvmTarget.JVM_17
    }
}

// The Kotlin Gradle plugin is compileOnly, so TestKit's injected classpath does not carry it, and a
// fixture applying it from the portal gets it in a classloader the gates cannot see. Only the fixture
// that needs Kotlin gets it, added to its runner's classpath; the others run without it, as a consumer
// that does not use Kotlin does. AGP is supplied the same way, to the Android fixture alone.
val testKitKotlin: Configuration = configurations.create("testKitKotlin")
val testKitAndroid: Configuration = configurations.create("testKitAndroid")
// The detekt Gradle plugin that renamed the task's `classpath` to `libraries`. A fixture swaps it in for the one the gate
// is built against, so type resolution is tested on both sides of the rename. Fixed on purpose: it is the first version
// with the rename, not one to keep current.
val testKitDetektRenamed: Configuration = configurations.create("testKitDetektRenamed")

dependencies {
    // binge.gates.detekt applies the detekt plugin itself, so it ships with these plugins.
    implementation(libs.detekt.gradlePlugin)
    // The comment rules in binge.gates.rules are loaded by detekt's own classloader, which supplies its API, so the
    // gate must not carry a second copy.
    compileOnly(libs.detekt.api)
    testImplementation(libs.detekt.api)
    testImplementation(libs.detekt.test)
    // compileOnly: a consumer that uses Kotlin already has it on its build classpath, and one that
    // does not must not be handed it. The detekt gate checks for it before touching its types.
    compileOnly(libs.kotlin.gradlePlugin)
    // The android-app convention configures AGP's DSL, which a consumer's build already has on its classpath.
    compileOnly(libs.android.gradlePlugin)
    testKitKotlin(libs.kotlin.gradlePlugin)
    testKitAndroid(libs.android.gradlePlugin)
    testKitDetektRenamed("dev.detekt:detekt-gradle-plugin:2.0.0-alpha.7")
    testImplementation(libs.junit.jupiter.api)
    testRuntimeOnly(libs.junit.jupiter.engine)
    testRuntimeOnly(libs.junit.platform.launcher)
}

tasks.validatePlugins {
    enableStricterValidation = true
    failOnWarning = true
}

tasks.test {
    // The comment rules are tested as they ship: in this plugin's jar, loaded by a real detekt run.
    dependsOn(tasks.jar)
    systemProperty("pluginJar", tasks.jar.get().archiveFile.get().asFile.absolutePath)
    inputs.files(testKitKotlin, testKitAndroid, testKitDetektRenamed)
    // The design-system tests read the fragments from outside this build, so an edit to one has to rerun them.
    inputs.files(fileTree("../detekt") { include("*.yml") }).withPathSensitivity(PathSensitivity.RELATIVE)
    systemProperty("testKitKotlin", testKitKotlin.asPath)
    systemProperty("testKitAndroid", testKitAndroid.asPath)
    systemProperty("testKitDetektRenamed", testKitDetektRenamed.asPath)
    useJUnitPlatform()
    testLogging {
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

gradlePlugin {
    plugins {
        register("translationStaleness") {
            id = "binge.gates.translation-staleness"
            implementationClass = "binge.gates.TranslationStalenessPlugin"
            displayName = "Translation staleness"
            description = "Fails when a translated source string changes without its translations being re-confirmed."
        }
        register("detekt") {
            id = "binge.gates.detekt"
            implementationClass = "binge.gates.DetektGatePlugin"
            displayName = "detekt wiring"
            description = "Applies detekt pinned to production source, with type resolution and an optional baseline."
        }
        register("baselineStaleness") {
            id = "binge.gates.baseline-staleness"
            implementationClass = "binge.gates.BaselineStalenessPlugin"
            displayName = "Baseline staleness"
            description = "Fails when the detekt baseline holds an entry the code no longer produces."
        }
        register("baselineStalenessAggregate") {
            id = "binge.gates.baseline-staleness-aggregate"
            implementationClass = "binge.gates.BaselineStalenessAggregatePlugin"
            displayName = "Baseline staleness, aggregated at the root"
            description = "Fails when a detekt baseline shared by several projects holds an entry none of them produces."
        }
        register("grpcAlignment") {
            id = "binge.gates.grpc-alignment"
            implementationClass = "binge.gates.GrpcAlignmentPlugin"
            displayName = "gRPC alignment"
            description = "Fails when the app's gRPC version is not the version the contracts build resolves."
        }
        register("moduleRules") {
            id = "binge.gates.module-rules"
            implementationClass = "binge.gates.ModuleRulesPlugin"
            displayName = "Module rules"
            description = "Fails when a module depends on, or sees, what its kind of module may not."
        }
        register("androidAppConvention") {
            id = "binge.conventions.android-app"
            implementationClass = "binge.gates.AndroidAppConventionPlugin"
            displayName = "Android app conventions"
            description = "What the Android apps share in their android block: the Java target, translation lint, build types and signing."
        }
        register("tvMaterialSeparation") {
            id = "binge.gates.tv-material-separation"
            implementationClass = "binge.gates.TvMaterialSeparationPlugin"
            displayName = "tv-material separation"
            description = "Fails when TV source imports Material 3 or phone source imports tv-material."
        }
    }
}
