package app.smallthingz.dict

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel
import java.util.zip.Inflater

/** Use the embedded title index directly. No per-title database or heap objects. */
internal class IndexedBlob private constructor(private val data: ByteBuffer) {
    companion object {
        private val magic = "WIKBLB09\u0001".toByteArray()
        private const val MAX = 64 * 1024 * 1024
        fun open(file: File): IndexedBlob? = RandomAccessFile(file, "r").use { source ->
            if (source.length() < magic.size) return null
            val bytes = ByteArray(magic.size)
            source.readFully(bytes)
            if (!magic.contentEquals(bytes)) return null
            require(source.length() <= Int.MAX_VALUE)
            IndexedBlob(source.channel.map(FileChannel.MapMode.READ_ONLY, 0, source.length()).order(ByteOrder.LITTLE_ENDIAN))
        }
    }
    private fun header(): String {
        val from = data.position()
        while (data.get().toInt() != 0) require(data.position() - from <= 65536)
        val n = data.position() - from - 1
        require(n > 0)
        return bytes(from, n).decodeToString(throwOnInvalidSequence = true)
    }
    private fun bytes(start: Int, size: Int): ByteArray =
        ByteArray(size).also { target -> data.duplicate().apply { position(start); get(target) } }
    init { data.position(magic.size) }
    val code = header()
    val language = header()
    val count = data.int
    private val blocks = data.int
    private val rows = data.position()
    init { require(count > 0 && blocks in 1..count && rows + 12L * count + 4L * (blocks + 1L) < data.limit()) }
    private val offsets = rows + 12 * count
    private val pool = offsets + 4 * (blocks + 1)
    private fun blockStart(i: Int) = data.getInt(offsets + i * 4)
    private fun titleStart(i: Int) = if (i == count) blockStart(0) else pool + data.getInt(rows + i * 12)
    private fun block(i: Int) = data.getInt(rows + i * 12 + 4)
    private fun record(i: Int) = data.getInt(rows + i * 12 + 8)

    fun validate(check: () -> Unit) {
        require(blockStart(0) > pool && blockStart(blocks) == data.limit())
        for (b in 0 until blocks) require(blockStart(b) < blockStart(b + 1))
        require(titleStart(0) == pool)
        var last = -1
        for (i in 0 until count) {
            if (i and 8191 == 0) check()
            val a = titleStart(i)
            val end = titleStart(i + 1)
            require(a >= pool && end <= blockStart(0) && end - a in 2..65537 && data[end - 1].toInt() == 0)
            val b = block(i)
            require(b in 0 until blocks && record(i) in 0 until MAX)
            if (last == b) require(record(i) > record(i - 1))
            else require(b == last + 1 && record(i) == 0)
            last = b
        }
        require(last == blocks - 1)
    }
    private fun compare(i: Int, query: ByteArray): Int {
        val start = titleStart(i)
        val length = titleStart(i + 1) - start - 1
        for (p in 0 until minOf(query.size, length)) {
            val d = (data[start+p].toInt() and 255) - (query[p].toInt() and 255)
            if (d != 0) return d
        }
        return if (length < query.size) -1 else 0
    }

    fun matches(key: String, dictionary: DictionaryInfo, exact: Boolean = false): Sequence<WordHit> = sequence {
        val prefix = key.toByteArray()
        var lo = 0
        var hi = count
        while (lo < hi) {
            val mid = (lo + hi) ushr 1
            if (compare(mid, prefix) < 0) lo = mid + 1 else hi = mid
        }
        while (lo < count && compare(lo, prefix) == 0) {
            if (exact && titleStart(lo + 1) - titleStart(lo) != prefix.size + 1) break
            yield(hit(lo++, dictionary))
        }
    }

    fun hit(i: Int, dictionary: DictionaryInfo): WordHit {
        require(i in 0 until count)
        val start = titleStart(i)
        val title = bytes(start, titleStart(i + 1) - start - 1).decodeToString(throwOnInvalidSequence = true)
        return WordHit(dictionary.id, title, language, "language", i.toLong(), 0, edition = dictionary.edition)
    }

    fun read(index: Int): ByteArray {
        require(index in 0 until count)
        val b = block(index)
        val start = blockStart(b)
        val size = blockStart(b + 1) - start
        require(size in 1..MAX + 65536)
        val stream = Inflater()
        try {
            stream.setInput(bytes(start, size))
            var decoded = ByteArray(65536)
            var used = 0
            while (!stream.finished()) {
                if (used == decoded.size) {
                    require(used < MAX)
                    decoded = decoded.copyOf(minOf(MAX, used * 2))
                }
                val n = stream.inflate(decoded, used, decoded.size - used)
                require(n > 0 || stream.finished()) { "Truncated dictionary block" }
                used += n
            }
            require(stream.remaining == 0)
            val first = record(index)
            val next = if (index+1 < count && block(index+1) == b) record(index+1) else used
            require(first >= 0 && first < next && next <= used)
            return decoded.copyOfRange(first, next)
        } finally { stream.end() }
    }
}
