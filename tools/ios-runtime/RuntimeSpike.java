import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Takes the place of Yingxia's `Runtime/AppleRuntime/Spike/RuntimeSpike.java` in its test app (the workflow copies
 * it there): instead of saying hello, it starts the engine inside the embedded JVM, with the engine's jars on the
 * class path, and asks it what a client asks first. The app writes what `run()` returns to `result.txt`.
 */
public final class RuntimeSpike {
    private static final int PORT = 19978;
    private static volatile Throwable failure;

    public static String run() throws Exception {
        long started = System.nanoTime();
        String vm = System.getProperty("java.vm.name") + " " + System.getProperty("java.version");
        File data = new File(System.getProperty("java.io.tmpdir"), "engine-data");
        Thread engine = new Thread(null, () -> {
            try {
                Class.forName("tvbox.engine.server.MainKt").getMethod("main", String[].class)
                    .invoke(null, (Object) new String[]{"--demo", "--port", String.valueOf(PORT), "--data", data.getPath()});
            } catch (Throwable error) {
                Throwable cause = error.getCause() != null ? error.getCause() : error;
                cause.printStackTrace();
                failure = cause;
            }
        }, "engine-main", 8L << 20);
        engine.setDaemon(true);
        engine.start();

        String base = "http://127.0.0.1:" + PORT + "/api/v1/";
        long deadline = System.nanoTime() + 300_000_000_000L;
        // The engine answers, then the demo config becomes its config: wait for the sites.
        Matcher key = null;
        while (key == null) {
            if (failure != null) throw new IllegalStateException("the engine's main failed: " + failure);
            if (System.nanoTime() > deadline) throw new IllegalStateException("the engine had no sites to show within 300 s");
            try {
                Matcher found = Pattern.compile("\"key\"\\s*:\\s*\"([^\"]+)\"").matcher(get(base + "sites"));
                if (found.find()) key = found; else Thread.sleep(500);
            } catch (IOException notYet) {
                Thread.sleep(500);
            }
        }
        double up = (System.nanoTime() - started) / 1e9;
        System.out.println("ENGINE_UP after " + up + " s");

        String site = key.group(1);
        long asked = System.nanoTime();
        String home = get(base + "sites/" + site + "/home");
        double first = (System.nanoTime() - asked) / 1e9;
        if (!home.contains("\"classes\"")) throw new IllegalStateException("not a home answer: " + home);
        asked = System.nanoTime();
        get(base + "sites/" + site + "/home?refresh=1");
        double again = (System.nanoTime() - asked) / 1e9;

        Runtime runtime = Runtime.getRuntime();
        long heap = (runtime.totalMemory() - runtime.freeMemory()) >> 20;
        return String.format("ENGINE_OK vm=%s startup=%.1fs site=%s home=%.1fs again=%.1fs heap=%dMB", vm, up, site, first, again, heap);
    }

    private static String get(String address) throws IOException {
        HttpURLConnection connection = (HttpURLConnection) URI.create(address).toURL().openConnection();
        connection.setConnectTimeout(2000);
        connection.setReadTimeout(120_000);
        try {
            int status = connection.getResponseCode();
            try (InputStream body = status >= 400 ? connection.getErrorStream() : connection.getInputStream()) {
                String text = body == null ? "" : new String(body.readAllBytes(), StandardCharsets.UTF_8);
                if (status != 200) throw new IOException("HTTP " + status + " from " + address + ": " + text);
                return text;
            }
        } finally {
            connection.disconnect();
        }
    }
}
