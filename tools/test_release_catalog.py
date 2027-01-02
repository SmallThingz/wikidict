from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import zlib

from release_catalog import pack


class ReleaseCatalogTest(unittest.TestCase):
    def test_join_by_digest_in_pair_order(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "dictionaries-v3.list").write_bytes(
                b"WikiDict/3\nf.wdb\t0\t2\t2\tb\tB\t0\th\nf.wdb\t2\t3\t3\ta\tA\t7\ti\n")
            updates = root / "updates-v1.list"
            updates.write_bytes(b"WikiDictUpdates/1\na\t0\t1\tx\t2\ty\t3\tz\nb\t6\t1\tu\t2\tv\t3\tw\n")
            magic, data = pack(root).split(b"\n", 1)
            self.assertEqual(magic, b"WikiDict")
            self.assertEqual(zlib.decompress(data),
                b"b\t6\t1\tu\t2\tv\t3\tw\tf.wdb\t0\t2\tB\t0\th\n"
                b"a\t0\t1\tx\t2\ty\t3\tz\tf.wdb\t2\t3\tA\t7\ti\n")
            updates.write_bytes(updates.read_bytes() + b"a\t0\t1\tx\t2\ty\t3\tz\n")
            with self.assertRaises(ValueError):
                pack(root)
