import org.gradle.api.DefaultTask
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.Optional
import org.gradle.api.tasks.TaskAction

open class BuildTask : DefaultTask() {
    @Input @Optional var rootDirRel: String? = null
    @Input @Optional var target: String? = null
    @Input @Optional var release: Boolean? = null

    @TaskAction
    fun assemble() {}
}