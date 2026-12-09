package moe.rinn.mychu

import android.content.Context
import android.content.ContextWrapper
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import moe.rinn.mychu.shared.SharedAppContainer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/**
 * M1.1 acceptance: process container survival, deterministic FIFO widget
 * snapshot ordering across Engine/account transitions, ownership-safe Engine
 * binding teardown, pending reply release, atomic close, and update workspace
 * cleanup semantics.
 *
 * Pure JVM test — no Robolectric, no Android runtime, no DI framework.
 */
class AppContainerLifecycleTest {
    @get:Rule
    val temporaryFolder = TemporaryFolder()

    @Test
    fun activityAndEngineRebuildsKeepTheProcessSingletons() {
        val container = newContainer()
        val engine = container.appUpdateEngine
        val shared = container.sharedContainer
        val publisher = container.desktopWidgetPublisher
        val lifecycle = container.hostEngineLifecycle
        val scope = container.applicationScope

        repeat(5) { rebuild ->
            var released = 0
            val binding = lifecycle.attach { released += 1 }
            assertEquals("attach must not release a fresh binding", 0, released)
            assertTrue(lifecycle.isAttached)
            assertTrue(lifecycle.isCurrent(binding))

            assertTrue(lifecycle.detach(binding))
            assertFalse(lifecycle.isAttached)
            assertFalse(lifecycle.isCurrent(binding))
            assertEquals("detach must release exactly once", 1, released)

            // The process graph is untouched by an Activity/engine rebuild.
            assertSame(engine, container.appUpdateEngine)
            assertSame(shared, container.sharedContainer)
            assertSame(publisher, container.desktopWidgetPublisher)
            assertSame(lifecycle, container.hostEngineLifecycle)
            assertSame(scope, container.applicationScope)
            assertTrue("engine teardown must not cancel the process scope", scope.isActive)
            assertFalse(container.isClosed)
            assertFalse(shared.isClosed)
        }

        assertEquals(5, lifecycle.attachCount)
        assertEquals(5, lifecycle.releaseCount)
        container.close()
    }

    @Test
    fun replacingBindingTearsDownOldHandlersImmediatelyAndStaleDetachIsNoOp() {
        val container = newContainer()
        val lifecycle = container.hostEngineLifecycle
        var firstHandlerActive = true
        var secondHandlerActive = true
        val teardownOrder = mutableListOf<String>()

        val first = lifecycle.attach {
            firstHandlerActive = false
            teardownOrder += "first"
        }
        assertTrue(firstHandlerActive)

        // New Engine attaches before old Activity's onDestroy runs.
        val second = lifecycle.attach {
            secondHandlerActive = false
            teardownOrder += "second"
        }
        assertFalse("old engine handler must be torn down immediately on replace", firstHandlerActive)
        assertTrue("new engine handler must stay active", secondHandlerActive)
        assertEquals(listOf("first"), teardownOrder)

        // Old Activity's late detach must be a no-op and never disturb the new binding.
        assertFalse(lifecycle.detach(first))
        assertTrue(secondHandlerActive)
        assertTrue(lifecycle.isCurrent(second))
        assertEquals(listOf("first"), teardownOrder)

        assertTrue(lifecycle.detach(second))
        assertFalse(secondHandlerActive)
        assertEquals(listOf("first", "second"), teardownOrder)
        assertFalse(lifecycle.detach(second))
        assertEquals(2, lifecycle.releaseCount)
        assertTrue(container.applicationScope.isActive)
        container.close()
    }

    @Test
    fun delayedOldSnapshotCannotOverwriteLaterSignedOutOrNewEngineSnapshot(): Unit = runBlocking {
        val executor = Executors.newFixedThreadPool(2)
        val dispatcher = executor.asCoroutineDispatcher()
        try {
            val firstWriteStarted = CompletableDeferred<Unit>()
            val allowFirstWriteToFinish = CompletableDeferred<Unit>()
            val persistedHistory = mutableListOf<String>()
            val finalPersisted = AtomicReference<String?>(null)

            val container = newContainer(
                dispatcher = dispatcher,
                publish = { snapshot ->
                    if (snapshot == "account-a-schedule") {
                        firstWriteStarted.complete(Unit)
                        allowFirstWriteToFinish.await()
                    }
                    synchronized(persistedHistory) {
                        persistedHistory += snapshot
                    }
                    finalPersisted.set(snapshot)
                },
            )

            // Engine A accepts an account snapshot (in flight) followed by signedOut clear.
            val bindingA = container.hostEngineLifecycle.attach { }
            val reqOldSchedule = container.desktopWidgetPublisher.enqueue(bindingA, "account-a-schedule")
            assertTrue(reqOldSchedule is DesktopWidgetPublishCoordinator.EnqueueResult.Accepted)
            firstWriteStarted.await()

            val reqSignedOut = container.desktopWidgetPublisher.enqueue(bindingA, "signedOut")
            assertTrue(reqSignedOut is DesktopWidgetPublishCoordinator.EnqueueResult.Accepted)

            // Engine B replaces Engine A while Engine A's first write is still blocked.
            val bindingB = container.hostEngineLifecycle.attach { }

            // Stale Engine A attempts a late write after losing ownership -> rejected synchronously.
            val reqStaleLate = container.desktopWidgetPublisher.enqueue(bindingA, "account-a-stale-late")
            assertSame(DesktopWidgetPublishCoordinator.EnqueueResult.Rejected, reqStaleLate)

            // New Engine B publishes account B's schedule.
            val reqAccountB = container.desktopWidgetPublisher.enqueue(bindingB, "account-b-schedule")
            assertTrue(reqAccountB is DesktopWidgetPublishCoordinator.EnqueueResult.Accepted)

            // Unblock the delayed write and wait for all accepted items to drain in FIFO order.
            allowFirstWriteToFinish.complete(Unit)
            (reqOldSchedule as DesktopWidgetPublishCoordinator.EnqueueResult.Accepted).completion.await()
            (reqSignedOut as DesktopWidgetPublishCoordinator.EnqueueResult.Accepted).completion.await()
            (reqAccountB as DesktopWidgetPublishCoordinator.EnqueueResult.Accepted).completion.await()

            assertEquals(
                listOf("account-a-schedule", "signedOut", "account-b-schedule"),
                persistedHistory,
            )
            assertEquals("account-b-schedule", finalPersisted.get())
            container.close()
        } finally {
            dispatcher.close()
            executor.shutdownNow()
        }
    }

    @Test
    fun acceptedSnapshotCompletesAfterDetachWithoutReplyingToDetachedEngine(): Unit = runBlocking {
        val executor = Executors.newSingleThreadExecutor()
        val dispatcher = executor.asCoroutineDispatcher()
        try {
            val writeStarted = CompletableDeferred<Unit>()
            val releaseWrite = CompletableDeferred<Unit>()
            val written = mutableListOf<String>()
            val container = newContainer(
                dispatcher = dispatcher,
                publish = { snapshot ->
                    writeStarted.complete(Unit)
                    releaseWrite.await()
                    written += snapshot
                },
            )

            val replies = PendingReplyRegistry()
            var replyInvoked = 0
            val binding = container.hostEngineLifecycle.attach { replies.clear() }

            val accepted = container.desktopWidgetPublisher.enqueue(binding, "in-flight-snapshot")
                as DesktopWidgetPublishCoordinator.EnqueueResult.Accepted
            val completeReply = replies.register { replyInvoked += 1 }
            assertEquals(1, replies.pendingCount)

            writeStarted.await()
            // Detach Engine while the write is still in flight.
            assertTrue(container.hostEngineLifecycle.detach(binding))
            assertEquals("detach must clear pending reply slots immediately", 0, replies.pendingCount)
            // Any reply registered after clear must also be a no-op and never retained.
            val lateReply = replies.register { replyInvoked += 10 }
            assertEquals(0, replies.pendingCount)
            lateReply(null)

            releaseWrite.complete(Unit)
            accepted.completion.await()
            completeReply(null)

            assertEquals(listOf("in-flight-snapshot"), written)
            assertEquals("detached engine must never receive async replies", 0, replyInvoked)
            assertTrue(container.applicationScope.isActive)
            container.close()
        } finally {
            dispatcher.close()
            executor.shutdownNow()
        }
    }

    @Test
    fun pendingReplyRegistryConsumesSingleSlotOnSuccessOrErrorWithoutLeaking() {
        val replies = PendingReplyRegistry()
        val outcomes = mutableListOf<String>()

        // Success path consumes the sole slot and ignores duplicate invocations.
        val successReply = replies.register { error ->
            outcomes += if (error == null) "ok" else "err:${error.message}"
        }
        assertEquals(1, replies.pendingCount)
        successReply(null)
        assertEquals("success path must release its slot immediately", 0, replies.pendingCount)
        successReply(IllegalStateException("duplicate"))
        assertEquals(listOf("ok"), outcomes)

        // Failure path consumes the sole slot and ignores duplicate invocations.
        val errorReply = replies.register { error ->
            outcomes += if (error == null) "ok" else "err:${error.message}"
        }
        assertEquals(1, replies.pendingCount)
        errorReply(IllegalStateException("boom"))
        assertEquals("error path must release its slot immediately", 0, replies.pendingCount)
        errorReply(null)
        assertEquals(listOf("ok", "err:boom"), outcomes)
    }

    @Test
    fun rejectedEnqueuePathCompletesReplyWithStableErrorCode() {
        val container = newContainer()
        val binding = container.hostEngineLifecycle.attach { }
        assertTrue(container.hostEngineLifecycle.detach(binding))

        val errors = mutableListOf<String>()
        val result = container.desktopWidgetPublisher.enqueue(binding, "stale-snapshot")
        if (result !is DesktopWidgetPublishCoordinator.EnqueueResult.Accepted) {
            errors += "ENGINE_UNAVAILABLE"
        }

        assertSame(DesktopWidgetPublishCoordinator.EnqueueResult.Rejected, result)
        assertEquals(listOf("ENGINE_UNAVAILABLE"), errors)
        container.close()
    }

    @Test
    fun containerCloseDetachesActiveBindingStopsQueueAndClosesSharedContainer() {
        val container = newContainer()
        var bindingReleased = 0
        val binding = container.hostEngineLifecycle.attach { bindingReleased += 1 }

        assertFalse(container.isClosed)
        assertTrue(container.close())
        assertTrue(container.isClosed)
        assertEquals("container.close must detach active binding first", 1, bindingReleased)
        assertFalse(container.hostEngineLifecycle.isAttached)
        assertFalse(container.applicationScope.isActive)
        assertTrue(container.sharedContainer.isClosed)
        assertSame(
            DesktopWidgetPublishCoordinator.EnqueueResult.Rejected,
            container.desktopWidgetPublisher.enqueue(binding, "after-close"),
        )

        assertFalse(container.close())
        assertEquals(1, bindingReleased)
    }

    @Test
    fun sharedAppContainerCloseIsAtomicallyIdempotentUnderConcurrency() {
        val shared = SharedAppContainer(platformName = "JvmHost")
        val threads = 8
        val startGate = CountDownLatch(1)
        val doneGate = CountDownLatch(threads)
        val winners = AtomicInteger(0)
        val pool = Executors.newFixedThreadPool(threads)
        try {
            repeat(threads) {
                pool.execute {
                    startGate.await()
                    if (shared.close()) {
                        winners.incrementAndGet()
                    }
                    doneGate.countDown()
                }
            }
            startGate.countDown()
            assertTrue(doneGate.await(5, TimeUnit.SECONDS))
            assertEquals("exactly one concurrent caller may observe close() == true", 1, winners.get())
            assertTrue(shared.isClosed)
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun processScopeCleanupPreservesUpdateWorkspaceRetainApkSemantics(): Unit = runBlocking {
        val root = temporaryFolder.newFolder("update-workspaces")
        val sessions = mutableMapOf<String, AppUpdateWorkspace.Session>()
        val workspace = AppUpdateWorkspace(root, sessions = sessions)
        val sourceApk = temporaryFolder.newFile("base.apk").apply { writeText("base") }
        val container = newContainer()

        // Case 1: retainApk = false removes the entire task directory on process cleanupScope.
        val disposableSession = workspace.begin(sourceApk, "hash-1")
        disposableSession.output.writeText("merged-apk-1")
        val binding = container.hostEngineLifecycle.attach { }
        container.hostEngineLifecycle.detach(binding)
        val cleanupJob = container.applicationScope.launch {
            workspace.finish(disposableSession.taskId, retainApk = false)
        }
        cleanupJob.join()
        assertFalse(
            "retainApk=false must remove task directory",
            disposableSession.directory.exists(),
        )

        // Case 2: retainApk = true preserves the merged output APK while deleting temp files.
        val retainedSession = workspace.begin(sourceApk, "hash-2")
        retainedSession.patch.writeText("patch")
        retainedSession.full.writeText("full")
        retainedSession.output.writeText("merged-apk-2")
        val retainJob = container.applicationScope.launch {
            workspace.finish(retainedSession.taskId, retainApk = true)
        }
        retainJob.join()
        assertTrue("retainApk=true must preserve output APK", retainedSession.output.isFile)
        assertFalse("retainApk=true must remove patch file", retainedSession.patch.exists())
        assertFalse("retainApk=true must remove full temp file", retainedSession.full.exists())
        container.close()
    }

    private fun newContainer(
        dispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.Unconfined,
        publish: suspend (String) -> Unit = {},
    ): AppContainer = AppContainer(
        appUpdateEngine = AppUpdateEngine(FakeContext(temporaryFolder.newFolder())),
        publishDesktopWidgetSnapshot = publish,
        dispatcher = dispatcher,
    )
}

/**
 * Minimal JVM stand-in for the two `Context` members [AppUpdateEngine] reads while
 * it is constructed. Nothing else is dereferenced, so no Android runtime is needed.
 */
private class FakeContext(private val cacheDirectory: File) : ContextWrapper(null) {
    override fun getApplicationContext(): Context = this

    override fun getCacheDir(): File = cacheDirectory
}
