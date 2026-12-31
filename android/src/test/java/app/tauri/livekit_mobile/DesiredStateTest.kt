package app.tauri.livekit_mobile

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DesiredStateTest {
    private val applied = mutableListOf<Boolean>()
    private val failed = mutableListOf<Boolean>()

    private fun state(apply: suspend (Boolean) -> Boolean = { true }) =
        DesiredState(false, { applied.add(it); apply(it) }, failed::add)

    @Test
    fun `a request that is already met does nothing`() = runBlocking {
        val state = state()
        state.want(false)
        assertTrue(state.settle())
        assertTrue(applied.isEmpty())
    }

    @Test
    fun `a request during an operation is applied after it`() = runBlocking {
        val publish = CompletableDeferred<Unit>()
        val state = state { if (it) publish.await(); true }

        state.want(true)
        val enable = async { state.settle() }
        yield()
        state.want(false)
        val disable = async { state.settle() }
        yield()
        assertEquals(listOf(true), applied)
        assertFalse(disable.isCompleted)

        publish.complete(Unit)
        assertTrue(enable.await())
        assertTrue(disable.await())
        assertEquals(listOf(true, false), applied)
        assertFalse(state.desired)
    }

    @Test
    fun `a failed request reports it and falls back to what is applied`() = runBlocking {
        val state = state { false }
        state.want(true)
        assertFalse(state.settle())
        assertFalse(state.desired)
        assertEquals(listOf(true), failed)

        assertEquals(listOf(true), applied)
        state.want(false)
        assertTrue(state.settle())
        assertEquals(listOf(true), applied)
    }

    @Test
    fun `a request that was replaced has nothing to fail`() = runBlocking {
        val publish = CompletableDeferred<Boolean>()
        val state = state { publish.await() }
        state.want(true)
        val enable = async { state.settle() }
        yield()
        state.want(false)
        publish.complete(false)

        assertTrue(enable.await())
        assertTrue(failed.isEmpty())
    }

    @Test
    fun `a new room gets the desired state and not the one from before the move`() = runBlocking {
        val state = state()
        state.want(true)
        state.settle()

        state.invalidate()
        state.want(false)
        assertTrue(state.settle())
        assertEquals(listOf(true, false), applied)

        state.want(true)
        state.settle()
        state.invalidate()
        assertTrue(state.settle())
        assertEquals(listOf(true, false, true, true), applied)
    }

    @Test
    fun `hold keeps operations out`() = runBlocking {
        val held = CompletableDeferred<Unit>()
        val state = state()
        val holder = async(Dispatchers.Unconfined) { state.hold { held.await() } }
        state.want(true)
        val enable = async(Dispatchers.Unconfined) { state.settle() }
        assertTrue(applied.isEmpty())

        held.complete(Unit)
        holder.await()
        assertTrue(enable.await())
        assertEquals(listOf(true), applied)
    }
}
