package binge.gates

import org.gradle.api.GradleException
import org.gradle.api.file.ConfigurableFileCollection

/**
 * The file collection a detekt task reads its type-resolution classpath from. detekt 2.0.0-alpha.7 renamed the
 * `Detekt` task's `classpath` to `libraries` and left the old getter in place, deprecated and unread, so wiring
 * `classpath` there runs detekt with no types and every type-resolved rule passes silently. It is looked up by name
 * because this build compiles against one detekt version and runs against whichever the consumer's build has.
 */
internal fun typeResolutionFiles(task: Any): ConfigurableFileCollection =
    collectionNamed(task, "getLibraries")
        ?: collectionNamed(task, "getClasspath")
        ?: throw GradleException(
            "binge.gates.detekt: ${task.javaClass.name} has neither `libraries` nor `classpath`, so there is nowhere " +
                "to put the classpath type resolution needs and every rule that needs it would silently never fire. " +
                "This detekt version is newer than the gate knows.",
        )

private fun collectionNamed(
    task: Any,
    getter: String,
): ConfigurableFileCollection? =
    task.javaClass.methods
        .firstOrNull { it.name == getter && it.parameterCount == 0 }
        ?.invoke(task) as? ConfigurableFileCollection
