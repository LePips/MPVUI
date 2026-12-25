package mpvui

import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class DiagnosticPrivacyTest {
    @Test fun defaultPlayerRejectsUnknownIssuerWithoutLoggingCredentials() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val name = "tls-ranges.mp4"
        val media = instrumentation.context.assets.open(name).use { it.readBytes() }
        LoopbackMediaServer(mapOf(name to media), socketFactory = loopbackTLSContext().serverSocketFactory).use { server ->
            val source = server.url(name, "syntheticUser:syntheticPassword") + "?signature=syntheticSignature"
            ActivityScenario.launch(PlaybackTestActivity::class.java).use { activity ->
                val player = MPVPlayer(instrumentation.targetContext)
                try {
                    activity.onActivity { it.video.player = player }
                    runBlocking {
                        val logs = mutableListOf<LogMessage>()
                        val sourceLog = CompletableDeferred<Unit>()
                        val observer = launch(start = CoroutineStart.UNDISPATCHED) {
                            player.logs.collect {
                                logs.add(it)
                                if (it.message.contains("https://")) sourceLog.complete(Unit)
                            }
                        }
                        try {
                            player.load(source, autoPlay = false)
                            val failure = withTimeout(15000) {
                                sourceLog.await()
                                player.state.first { it.state == PlaybackState.FAILED }.error
                            }
                            assertTrue(failure is PlayerError.LoadFailed)
                            assertTrue(server.acceptedConnection)
                            assertFalse(server.requested(name))
                            assertTrue(logs.any { it.message.contains("https://[redacted]") })
                            assertFalse(logs.any { it.toString().contains("synthetic") })
                            assertFalse(failure!!.message.contains("synthetic"))
                        } finally {
                            observer.cancel()
                        }
                    }
                } finally {
                    runCatching { activity.onActivity { it.video.player = null } }
                    player.close()
                }
            }
        }
    }
}
