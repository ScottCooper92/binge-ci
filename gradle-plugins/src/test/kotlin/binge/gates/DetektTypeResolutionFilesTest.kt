package binge.gates

import org.gradle.api.GradleException
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.testfixtures.ProjectBuilder
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows

class DetektTypeResolutionFilesTest {
    private val project = ProjectBuilder.builder().build()

    class OnlyClasspath(
        private val files: ConfigurableFileCollection,
    ) {
        fun getClasspath(): ConfigurableFileCollection = files
    }

    class Renamed(
        private val classpath: ConfigurableFileCollection,
        private val libraries: ConfigurableFileCollection,
    ) {
        fun getClasspath(): ConfigurableFileCollection = classpath

        fun getLibraries(): ConfigurableFileCollection = libraries
    }

    @Test
    fun `an older detekt gets its classpath`() {
        val classpath = project.files()

        assertSame(classpath, typeResolutionFiles(OnlyClasspath(classpath)))
    }

    @Test
    fun `a detekt that renamed the property gets libraries, not the unread classpath`() {
        val classpath = project.files()
        val libraries = project.files()

        assertSame(libraries, typeResolutionFiles(Renamed(classpath, libraries)))
    }

    @Test
    fun `a task with neither fails loudly and says why`() {
        val failure = assertThrows<GradleException> { typeResolutionFiles(Any()) }

        assertTrue(failure.message.orEmpty().contains("neither `libraries` nor `classpath`"), failure.message)
    }
}
