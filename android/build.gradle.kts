allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Some Flutter plugins (e.g. file_picker) pin an older compileSdk than the app
// and its transitive plugins require, which fails the AAR metadata check. After
// all projects are configured, force every Android subproject up to 36. Done in
// projectsEvaluated (not afterEvaluate) because evaluationDependsOn(":app") above
// means subprojects are already evaluated by the time our blocks run.
subprojects {
    // Skip projects already evaluated (e.g. :app, pre-evaluated by the
    // evaluationDependsOn above and which sets its own compileSdk = 36).
    // afterEvaluate runs after the plugin's build.gradle sets its compileSdk but
    // before AGP locks it — projectsEvaluated is too late for AGP 9.
    if (state.executed) return@subprojects
    afterEvaluate {
        val android = extensions.findByName("android") ?: return@afterEvaluate
        android.withGroovyBuilder {
            val current = getProperty("compileSdk") as? Int ?: 0
            if (current < 36) {
                setProperty("compileSdk", 36)
                println(">>> forced ${project.path} compileSdk $current -> 36")
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
