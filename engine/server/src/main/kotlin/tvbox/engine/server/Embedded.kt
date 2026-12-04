package tvbox.engine.server

import java.io.File
import java.io.FileOutputStream
import java.io.PrintStream

/**
 * The engine inside an app that hosts the JVM itself (iOS, where the JVM is linked into the app and no process can
 * be started): what the app's native side calls once the JVM is up. Everything the engine prints goes to [log],
 * which the app reads when the engine does not come up. Does not return while the engine runs.
 */
fun runEmbedded(port: Int, data: String, log: String) {
    // Appended: the app has written how the start went so far.
    val out = PrintStream(FileOutputStream(File(log).apply { parentFile?.mkdirs() }, true), true, "UTF-8")
    System.setOut(out)
    System.setErr(out)
    println(
        "engine starting on 127.0.0.1:$port, data in $data (${System.getProperty("java.vm.name")} " +
            "${System.getProperty("java.vm.version")}, ${System.getProperty("os.name")} ${System.getProperty("os.arch")})",
    )
    try {
        main(arrayOf("--port", port.toString(), "--data", data))
    } catch (e: Throwable) {
        e.printStackTrace()
        throw e
    }
}
