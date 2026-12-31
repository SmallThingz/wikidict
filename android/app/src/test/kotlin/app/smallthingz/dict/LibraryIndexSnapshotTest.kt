package app.smallthingz.dict

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.*
import org.junit.Test

class LibraryIndexSnapshotTest {
    private class Mapping(val id: String)
    private fun dictionary(id: String) = DictionaryInfo(id, id, "en", "language", 1, 10L)

    @Test fun onlyNewIdsOpenAndRetainedMappingsSurvivePublication() {
        val a = Mapping("a")
        val b = Mapping("b")
        val prior = LibraryIndexSnapshot(listOf(dictionary("a"), dictionary("b")), mapOf("a" to a, "b" to b))
        val requested = ArrayList<String>()
        val next = libraryIndexSnapshot(listOf(dictionary("b"), dictionary("c"), dictionary("missing")), prior.indexes) { id ->
            requested += id
            if (id == "missing") null else Mapping(id)
        }
        assertEquals(listOf("c", "missing"), requested)
        assertSame(b, next.indexes["b"])
        assertEquals(listOf("b", "c", "missing"), next.dictionaries.map { it.id })
        assertEquals(setOf("b", "c"), next.indexes.keys)
        assertEquals(setOf("a", "b"), prior.indexes.keys)
        assertSame(a, prior.indexes["a"])
    }

    private class Publisher(initial: LibraryIndexSnapshot<Mapping>) {
        @Volatile var snapshot = initial
    }

    @Test fun pairedSnapshotsStayConsistentUnderConcurrentPublication() {
        val publisher = Publisher(libraryIndexSnapshot(listOf(dictionary("initial")), emptyMap()) { Mapping(it) })
        val failure = AtomicReference<Throwable?>()
        val ready = CountDownLatch(3)
        val release = CountDownLatch(1)
        val observed = AtomicInteger()
        val readers = List(3) {
            Thread {
                ready.countDown()
                try {
                    check(release.await(5, TimeUnit.SECONDS))
                    repeat(10000) {
                        val snapshot = publisher.snapshot
                        val ids = snapshot.dictionaries.map { it.id }.toSet()
                        check(snapshot.indexes.keys == ids)
                        check(snapshot.indexes.all { (id, mapping) -> id == mapping.id })
                        observed.incrementAndGet()
                    }
                } catch (t: Throwable) { failure.compareAndSet(null, t) }
            }.apply { isDaemon = true; start() }
        }
        assertTrue(ready.await(5, TimeUnit.SECONDS))
        release.countDown()
        repeat(5000) { i ->
            publisher.snapshot = libraryIndexSnapshot(listOf(dictionary("common"), dictionary("generation$i")),
                publisher.snapshot.indexes) { Mapping(it) }
        }
        readers.forEach { it.join(5000); assertFalse(it.isAlive) }
        failure.get()?.let { throw AssertionError("Mixed dictionary/index generation", it) }
        assertEquals(30000, observed.get())
    }
}
