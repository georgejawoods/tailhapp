import org.gradle.api.Plugin
import org.gradle.api.Project

open class RustExtension {
    var rootDirRel: String? = null
}

class RustPlugin : Plugin<Project> {
    override fun apply(project: Project) {
        project.extensions.create("rust", RustExtension::class.java)
    }
}