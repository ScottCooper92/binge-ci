# Shared Gradle gates

Gradle plugins for the build checks the consumers share. Each one wires its task into `check`, so a
consumer's `./gradlew build` runs it with nothing else to remember.

They used to be copied between repositories, like the bots were. This is the one copy.

This is a Gradle included build, not a published artifact. A consumer already pins binge-ci by
commit, so the gates arrive at that commit with no new repository and no new pin.

## The plugins

| Plugin id | Task | Fails when |
| --- | --- | --- |
| `binge.gates.translation-staleness` | `checkTranslationStaleness` | A translated source string changed and its translations were not re-confirmed. |
| `binge.gates.detekt` | `detekt` | detekt finds a new violation. The plugin is the wiring; the rules are the consumer's. |
| `binge.gates.baseline-staleness` | `checkBaselineStaleness` | The detekt baseline holds an entry the code no longer produces. |
| `binge.gates.baseline-staleness-aggregate` | `checkBaselineStaleness`, at the root | A baseline several projects share holds an entry none of them produces. |
| `binge.gates.tv-material-separation` | `checkTvMaterialSeparation` | TV source imports Material 3, or phone source imports tv-material. |
| `binge.gates.grpc-alignment` | `checkGrpcAlignment` | The app's gRPC version is not the one the contracts build's catalog resolves. |
| `binge.gates.module-rules` | `checkModuleRules`, at the root | A module depends on, or sees, what its kind of module may not. |

### Translation staleness

Lint catches a missing translation, an extra one and a drifted placeholder. It does not catch a
reworded source string, because the translation is still there and still well-formed. So the hash
of every translated source string is committed, and the check fails when one moves.

The fix is to read the translation it names, then run `./gradlew updateTranslationHashes` and
commit the hash file. There is no allowlist: re-stamping is the record that someone looked.
The hash file can be union-merged (`merge=union`); a key left on two lines fails the check, so re-stamp.

Apply it to the project at the repository root, or to the one module that holds the strings.

```kotlin
translationStaleness {
    hashFile = layout.settingsDirectory.file("translation-hashes.txt") // the default
    excludes.add("shared-ui/**") // an included build that checks its own strings
}
```

`rootDirectory` (default: the settings directory) is what paths and module keys are relative to.
`includes` and `excludes` are globs under it, and `stringFiles` adds files by hand.

### detekt

Applies detekt 2.x (`dev.detekt`) at the version in this build's catalog, so a consumer applies
`binge.gates.detekt` in its place. A consumer's `detekt.yml` and baseline have to be 2.x's: the
rule and config names changed from 1.x. detekt 2.x will not apply without the Kotlin Gradle plugin
on the build classpath, so the gate fails at once with a message saying so. It does three things a
bare detekt setup does not.

- **Production source only.** Every detekt task reads `src/main`, minus files named `…PreviewData.kt`.
  On a Kotlin Multiplatform module, with `sourceDirectory` unset, it reads every `src/*Main`
  directory (`commonMain`, `jvmMain`, `androidMain`, and so on) and never a `*Test` one. Setting
  `sourceDirectory` still wins on either.
- **Type resolution.** A detekt task carries no classpath by default, and without one the rules
  that need types load and never fire. `UnsafeCallOnNullableType`, the `!!` ban, is one. The plugin
  wires the compile classpath of one Kotlin compilation onto every detekt task: `main` on a JVM
  project, `debug` on an Android one. On a Kotlin Multiplatform module it is `main` of the `jvm`
  target, or of the Android target when there is no `jvm` target. That classpath resolves
  `commonMain` and the chosen target's own source set. The other platforms' source sets are
  analysed without types, so the type-resolved rules do not fire there. `typeResolutionCompilation`
  overrides the compilation.
- **Compiler errors.** detekt prints `There were N compiler errors found during analysis` and
  still passes. A type-resolved rule is blind to code that did not resolve, so the `!!` ban goes
  quiet there with a green build. The gate reads that line. With `allowedCompilerErrors` unset it
  only warns, and names the number to set. With it set, a higher count fails the build, and a
  lower one says to lower the limit, down to 0, so the number can only go down.
- **An optional baseline**, so the gate can be zero new findings rather than zero total.

```kotlin
detektGate {
    baselineFile = layout.settingsDirectory.file("detekt-baseline.xml") // unset means no baseline
    customRulesProject = ":detekt-rules" // unset means none
}
```

`configFile` defaults to `detekt.yml` in the settings directory. `additionalConfigs` adds files read after it, such as a
shared fragment from the `binge-ci` submodule (`additionalConfigs.from(layout.settingsDirectory.file("binge-ci/detekt/design-system-bans.yml"))`).
detekt reads a later file over an earlier one key by key and replaces a list rather than merging it, so a fragment owns the
lists it sets. The gate refuses a build in which two config files set the same list (`checkDetektConfigClashes`), naming the list and the files, since the earlier file's entries would otherwise be dropped silently. Empty by default, which changes nothing. `sourceDirectory`, `excludes`,
`jvmTarget` (`17`), `buildUponDefaultConfig` (true), `parallel` (false, while the detekt 2.0 alpha crashes with it on; `parallel = true` turns it back on) and
`typeResolutionCompilation` and `allowedCompilerErrors` (unset: report only) cover the rest. The custom rules stay in the consumer; only the wiring
is shared.

### Android app conventions

`binge.conventions.android-app` configures what the Android apps share in their `android {}` block, once AGP's application
plugin is applied, in either order. It is the first block of a convention plugin; more arrive as their own changes.

- **Java and Kotlin target.** 17, for `compileOptions` and for every Kotlin compile task. `androidAppConvention { jvmVersion = 21 }` moves both; it is read after the app's own build script has run.
- **Translation lint.** `MissingTranslation`, `ExtraTranslation`, `MissingQuantity`, `UnusedQuantity`, `StringFormatMatches`,
  `StringFormatCount` and `UnusedResources` are errors. A locale is complete or it does not exist, and a removed call site
  cannot leave its string and translations behind with a green build.
- **Locale config and build config.** `generateLocaleConfig` on, so the app is offered in the per-app language picker and
  adding a locale is one directory (it needs a `res/resources.properties` with `unqualifiedResLocale`, or the locale
  config task fails), and `buildConfig` on. Unit tests include Android resources, for Robolectric screens built
  from `stringResource` and `dimensionResource`.
- **Build types.** Debug installs beside release (`applicationIdSuffix = ".debug"`) and ships the en-XA and ar-XB pseudo
  locales. Release turns optimization on. `-PminifyDebug` (any value but `false`) turns it on for debug too, so a device lane can run the minified
  build: it must stay identical to release, or the lane stops proving what release ships.
- **Signing.** Debug uses `app/debug.keystore` at the repository root, with AOSP's debug credentials, when the file exists
  (`androidAppConvention { debugKeystore = ... }` moves it, and is read after the app's own build script has run), so every machine and runner signs debug builds with one key. Release is
  signed from `keystore.properties` at the root (gitignored) or the environment (`RELEASE_STORE_FILE`, `RELEASE_STORE_PASSWORD`,
  `RELEASE_KEY_ALIAS`, `RELEASE_KEY_PASSWORD`), and with none of them the release build is unsigned. An empty variable counts as unset, since a workflow
  passes a secret that was never set as an empty string.
- **Version.** `VERSION_CODE` and `VERSION_NAME` from the environment, with `1` and `0.1.0` for a local build.

What an app differs in stays in its own block: its namespace, application id, SDK levels, instrumentation runner, build
config fields, managed devices, Compose and signing secrets. A value the app sets is read after the plugin, so it wins, except the JVM target: the Kotlin
compile tasks take it from `androidAppConvention { jvmVersion }` only, so set it there and not in a `kotlin {}` block. The plugin needs
AGP and the Kotlin Gradle plugin on the app's build classpath.

### Comment rules

Four lexical comment rules ship in the plugin's own jar, under the rule set id `binge`. They need no type resolution and
no per-repository allowlist.

- `BannerComment` flags a ruler or banner comment (a run of `-`, `=`, `_`, `~` or box-drawing characters).
- `ConsecutiveInlineComments` flags more than `threshold` standalone `//` lines in a row (default 3).
- `DeclarationCommentShouldBeKDoc` flags a `//` comment placed above a declaration, which belongs in KDoc.
- `KDocLength` caps the prose lines of a class, function or property KDoc (`classThreshold`, `functionThreshold`,
  `propertyThreshold`; block tags are not counted).

`detektGate { commentRules = true }` loads them onto the detekt run and turns all four on, with the thresholds below, in a
config read before the consumer's own `detekt.yml`. A repository takes its findings when it sets the option, and overrides
any value by setting the same key under `binge:` in its own file. Without the option the rules are not loaded. The
shipped thresholds:

```yaml
binge:
  BannerComment:
    active: true
  ConsecutiveInlineComments:
    active: true
    threshold: 3
  DeclarationCommentShouldBeKDoc:
    active: true
  KDocLength:
    active: true
    classThreshold: 6
    functionThreshold: 6
    propertyThreshold: 6
```

Expect findings on the first run in a repository that has not carried them. `customRulesProject` still loads a
repository's own rules next to these. The rules are tested as they ship, in a real detekt run from the plugin jar.

### The shared base config

`detektGate { baseConfig = true }` reads a base config before the consumer's own `detekt.yml`, so each repository keeps
only what is its own. It is off by default, since it brings rules a repository has not met yet. It records deviations
from detekt's defaults, so keep `buildUponDefaultConfig` on. What it sets:

- **Compose-calibrated limits.** `CyclomaticComplexMethod` ignores `@Composable`, and `CognitiveComplexMethod`,
  `NestedBlockDepth`, `LongParameterList`, `LongMethod` and `TooManyFunctions` are above detekt's defaults, because a
  screen composable nests scopes and threads one lambda per destination without being a smell.
- **Rules that misfire on this code, off.** `UnreachableCode`, `UnnecessarySafeCall`, `RedundantSuspendModifier`,
  `MatchingDeclarationName`, `NoNameShadowing`, `UseOrEmpty` and `UnusedPrivateProperty` (in 2.0.0-alpha.6), with the
  reason beside each in the file.
- **Bans that are the same everywhere.** The `!!` ban (`UnsafeCallOnNullableType`, which needs the type resolution the
  gate wires), `SwallowedException`, `TooGenericExceptionCaught`, `ForbiddenComment` for `TODO`, `FIXME` and `STOPSHIP`,
  `ReturnCount` excluding guard clauses, and `MagicNumber` tuned to real logic.
- **Annotations that exempt a framework shape.** `@Composable`, `@Preview`, `@PreviewParameter`, `@Provides` and `@Module`.
- **Left to the consumer.** A ban on one API of its own, such as a `ForbiddenMethodCall` list, and the excludes for its
  own generated or API-surface files.

The consumer's file is read after the base, so it overrides any value. A list is replaced, not merged: a consumer
that sets `TooManyFunctions.excludes` restates `'**/*Previews.kt'` if it wants to keep it. The clash check does not count
the base, since replacing its list is the point; it still refuses two of the consumer's own files setting one list.
The file is `src/main/resources/binge/gates/detekt-base.yml` in this build, unpacked into `build/binge-gates` by
`writeDetektBaseConfig` before detekt runs.

### Preview data that stays analysed

An excluded file is not analysed, and an `internal` declaration in it is invisible to detekt: the
module's compiled classes are a binary dependency, and `internal` stops at the module boundary. Every
reference to it counts as a compiler error, and the rules that need types go quiet for the caller with
a green build. `suppressedPaths` lists globs that are analysed so they resolve, and never reported on:

```kotlin
detektGate {
    suppressedPaths = listOf("**/*PreviewData.kt") // the same glob in `excludes` is dropped; empty by default, which changes nothing
    suppressedRuleSets = listOf("binge", "Compose") // custom rule sets beyond detekt's own
}
```

The gate writes a config layer with `excludes` on each built-in rule set and each one named in
`suppressedRuleSets`, after the consumer's `detekt.yml`. A rule set not named there reports on the
suppressed paths. detekt reads a later config file over an earlier one, so a rule set that already
carries its own `excludes` in `detekt.yml` would have them replaced by the layer, and the files it left
out would start reporting. The task fails and names the set instead; a rule's own `excludes` is fine.

### Baseline staleness

detekt passes on a baseline entry that matches nothing. An orphaned entry reads as debt still owed,
and it absorbs the next real finding of that rule in that file. This plugin runs detekt once more
with no baseline, as `detektWithoutBaseline`, and fails on any baselined rule and file the run no
longer reports.

It applies `binge.gates.detekt` and reads the same config, source and `baselineFile`, so the two runs
agree on which rules are on. With no baseline set, or none on disk, both tasks skip.

That is the per-project mode, and the default: each project's baseline is judged by that project's
findings. A build whose projects share one root baseline needs the aggregate mode instead. There,
each project sees only its own findings, so every entry another project owns looks stale.

Apply `binge.gates.baseline-staleness` to each project as before, pointing `baselineFile` at the
root file. Set the aggregate property for the whole build, and apply
`binge.gates.baseline-staleness-aggregate` to the root project:

```properties
# root gradle.properties
binge.gates.baseline-staleness.aggregate=true
```

```kotlin
// each project
detektGate {
    baselineFile = layout.settingsDirectory.file("detekt-baseline.xml")
}

// root build.gradle.kts
plugins {
    id("binge.gates.baseline-staleness-aggregate")
}

baselineStalenessAggregate {
    baselineFile = layout.projectDirectory.file("detekt-baseline.xml") // the default
}
```

The property tells each project to skip its own check. Each project publishes its
`detektWithoutBaseline` report as an outgoing variant. The root `checkBaselineStaleness` resolves
that variant from every subproject, and fails only on an entry no project produces any more. A
project that does not apply `binge.gates.baseline-staleness` publishes nothing, so its findings keep
no entry alive. The root plugin refuses to apply without the property.

The property and the root plugin go together. With the property set and no root plugin, every
project skips its own check, and nothing checks the baseline at all.

Nothing reads another project's model, so the aggregate works under Gradle's Isolated Projects. Its
test runs with `org.gradle.unsafe.isolated-projects=true`. Name the baseline through
`layout.settingsDirectory` rather than `rootProject`, which Isolated Projects does not allow.

### tv-material separation

`androidx.tv.material3` and `androidx.compose.material3` each ship a `MaterialTheme`. The symbols
share a simple name, so the wrong import compiles and renders subtly wrong. The check reads import
lines only, so the package names can still appear in prose.

A file is **TV source** if it sits under one of `tvModulePaths`, or has a `tvPackage` segment in its
path. A file under one of `neutralPackages` may import neither library. Everything else is **phone
source**. The one sanctioned crossing is a token adapter, named in `allowlist`.

```kotlin
tvMaterialSeparation {
    sources.from(fileTree(".") { include("**/src/**/*.kt"); exclude("**/build/**") })
    tvModulePaths.add("ui-tv")
    tvPackage = "tv" // the default
    neutralPackages.add("catalog/registry")
    allowlist.add("ui-tv/src/main/kotlin/com/example/tv/theme/Tokens.kt")
    themeTypeNames.addAll("AppColors", "AppShapes") // quoted in the failure message
}
```

`sources` is required: a check that finds no files fails rather than passing. Paths are relative to
`rootDirectory`, which defaults to the settings directory. To keep the allowlist in a file, read it
into the property: `allowlist.addAll(file("tv-allowlist.txt").readLines().filter { it.isNotBlank() })`.

### gRPC alignment

Generated gRPC stubs and the gRPC runtime have to be the same version, and the contracts submodule's own catalog says
which. A comment saying the two "must agree" is not a check, and the disagreement only shows when the stubs meet a
runtime that is not theirs. The check reads the `[versions]` table of both catalogs and fails when the values differ.

```kotlin
grpcAlignment {
    contractsCatalog = layout.settingsDirectory.file("contracts/gradle/libs.versions.toml") // required
    catalog = layout.settingsDirectory.file("gradle/libs.versions.toml")                    // the default
    versionKey = "grpc"                                                                     // the default
    contractsVersionKey = "grpc"                                                            // defaults to versionKey
}
```

- It fails, and does not pass, when either file is missing, when the key is absent from either, or when
  `contractsCatalog` is not set. A check that compares nothing passes everything. The message for a missing contracts
  catalog says to run `git submodule update --init`.
- A version written as a plain string or as a `{ strictly = "..." }`, `{ require = "..." }` or `{ prefer = "..." }`
  table is read. A line outside `[versions]` is ignored, so a library named `grpc` is not read as a version.
- Apply it to the project at the repository root. Paths are reported relative to `rootDirectory`, which defaults to
  the settings directory.

### Module rules

A data module should not see a UI toolkit, a dependency-injection framework or a vendor SDK, and a client module
should never depend on the application module. The layers are the consumer's, so the check owns none of them: they
are configuration, and the check owns only the comparison and the failure message.

Apply it to the **root** project and configure it there. The settings can go anywhere in the root script.

```kotlin
moduleRules {
    kind("contracts") { projects(":contracts") }
    kind("data") {
        projects(":data:*")                      // `*` is one path segment, `**` any number
        mayDependOn("contracts")                 // its own kind is always allowed
        forbid("androidx.compose.*", "com.google.dagger:*") // group:artifact, `*` is any run of characters
    }
    kind("client") { projects(":client:*"); mayDependOn("data", "contracts") }
    kind("app") { projects(":app"); mayDependOn("client", "data", "contracts") }
}
```

- **Depends on.** Every direct project dependency in a module's resolved classpaths must go to its own kind or a
  kind it `mayDependOn`. A dependency on a project in no kind fails.
- **Sees.** A `forbid` pattern is held against everything the resolved classpaths reach, so a library that arrives
  through another library counts. The failure names the dependency it came through.
- **Which classpaths.** Every variant's compile and runtime classpath, and not the test ones: a JVM module's `test*`
  classpaths, test fixtures included, and an Android module's `*UnitTest*` and `*AndroidTest*` ones. The pattern
  `*Test*` is what leaves them out, so it also drops a flavour whose name contains `Test`. `configurations`,
  `excludeConfigurations` and `ignoreProjects` add to those built-in lists and never replace them, with `*` as a
  wildcard, so adding to one cannot bring the test classpaths back or put the root project in a kind. They are read
  once every project is evaluated, so they can be set anywhere in the root script. A classpath that does not resolve
  fails the check, since a partial view is how a ban is missed.
  Each project resolves its own classpaths in a `collectModuleGraph` task and writes a small report under its
  `build/module-rules/`, which `checkModuleRules` reads, so the check is safe with `org.gradle.parallel=true` and the
  configuration cache.
- **Fails closed.** A project in no kind fails (`requireEveryProject`, on by default; `ignoreProjects` adds projects to
  skip, and the root `:` is always skipped), and so does a project in two kinds, a path pattern that matches no project, and a
  `mayDependOn` that names no kind.
- **Included builds.** A library a consumer takes from an included build, through `includeBuild` with a dependency
  substitution, is not a project of this build: its path is relative to its own build, so `:core` there is not `:core`
  here. It is held to `forbid` by its coordinates instead, both the module the dependency asked for (the one the
  substitution replaced) and the included project's own `group:name`, and the failure names the dependency it came
  through. It is never read as a project edge, so it needs no kind. This holds wherever the consumer's own build
  sits: run as an included build of a parent composite, its own projects are still its own.
- **The configuration cache.** The classpaths reach the task as Gradle's own lazy resolution results, so the check
  works with it on, and a functional test runs it again from the cache.

## Using them

Include the build in `settings.gradle.kts`, at the path where the consumer has binge-ci checked out:

```kotlin
pluginManagement {
    includeBuild("binge-ci/gradle-plugins")
}
```

Then apply a plugin by id, with no version:

```kotlin
plugins {
    id("binge.gates.detekt")
    id("binge.gates.baseline-staleness")
}
```

Each consumer adopts the gates in a PR of its own, replacing its copy of the check in the same PR.
Nothing here changes a consumer's build until it does.

## Versions

`gradle/libs.versions.toml` pins detekt, the Kotlin Gradle plugin and JUnit to the consumers'
versions. The Kotlin plugin is compiled against and never shipped: the consumer's build supplies it.
The Gradle wrapper matches the consumers' too.

## Its own gate

`./gradlew build` in this directory compiles the plugins, validates them and runs the tests. The
other gates are tested against a case they must pass and a case they must fail, because a gate
that breaks usually breaks by passing everything. `binge.gates.detekt` is tested end to end: its
custom rules are wired into `detektPlugins`, type resolution makes the `!!` ban fire on a JVM project
and on an Android one, an Android module's `BuildConfig` resolves, and baseline staleness runs against
detekt's own output. CI runs it as the `gradle-plugins` job.
