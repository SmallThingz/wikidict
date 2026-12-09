"""Cross-check redirect SQL edges and trace their local destinations in the same XML export.

The graph retains redirect rows and their distinct destinations, not article bodies
or the whole page catalogue. A terminal page is not necessarily a dictionary entry.
"""
from collections import Counter


def target_name(names, ns, key, interwiki):
    if ns not in names:
        raise ValueError(f'Unknown redirect target namespace {ns}')
    return ((interwiki + b':' if interwiki else b'') + (names[ns] + b':' if ns else b'')
            + key.replace(b'_', b' '))


class SourceRedirectGraph:
    def __init__(self, records):
        self.edges = {}
        self.fragments = 0
        for pid, ns, key, iw, fragment in records:
            if pid in self.edges:
                raise ValueError(f'Duplicate redirect SQL page {pid}')
            self.edges[pid] = (ns, key, iw)
            self.fragments += bool(fragment)
        self.names = None
        self.case = None
        self.local = {}
        self.main = set()
        self.matched = 0

    def declarations(self, rows):
        declared, cases = {}, {}
        for ns, name, case in rows:
            if ns in declared or bool(ns) != bool(name) or case not in ('first-letter', 'case-sensitive'):
                raise ValueError(f'Invalid or repeated XML redirect namespace {ns}')
            declared[ns] = name.encode()
            cases[ns] = case
        if 0 not in declared:
            raise ValueError('Missing main XML namespace')

        if self.names is not None:
            if self.names != declared or self.case != cases:
                raise ValueError('Namespace declarations differ across XML parts')
            return
        self.names, self.case = declared, cases
        for pid, (ns, key, iw) in self.edges.items():
            target = target_name(declared, ns, key, iw)
            self.edges[pid] = (target, bool(iw))
            if not iw:
                place = self.local.setdefault(target, [ns, None])
                if place[0] != ns:
                    raise ValueError('Ambiguous local redirect target namespace')

    def page(self, pid, ns, title, redirect):
        # Only accept direct XML page metadata. A revision whose body has a
        # size or checksum error must not become a trusted content witness.
        if self.names is None or ns not in self.names or not title:
            raise ValueError(f'Missing XML title or namespace at page {pid}')
        raw = title.encode()
        if ns and not raw.startswith(self.names[ns] + b':'):
            raise ValueError(f'XML title does not belong to its declared namespace at page {pid}')
        place = self.local.get(raw)
        if place is not None:
            if place[0] != ns or place[1] is not None:
                raise ValueError(f'Ambiguous or wrong-namespace redirect destination at page {pid}')
            place[1] = pid
        edge = self.edges.get(pid)
        if redirect is None and edge is None:
            return
        if edge is None or redirect is None or edge[0] != redirect.encode():
            raise ValueError(f'XML and SQL redirect differ at page {pid}')
        self.matched += 1
        if ns == 0:
            self.main.add(pid)

    def summary(self):
        if self.names is None or self.matched != len(self.edges):
            raise ValueError('Redirect SQL includes pages not matched in the XML')
        # Path compression makes shared chains linear in their number of
        # edges. No recursion, depth cutoff, or fabricated terminal for cycles.
        resolved = {}
        cycles = 0
        for start in self.edges:
            if start in resolved:
                continue
            path = {}
            node = start
            while node in self.edges and node not in resolved and node not in path:
                path[node] = None
                target, remote = self.edges[node]
                if remote:
                    outcome, depth = 'interwiki', 0
                    break
                ns, node = self.local[target]
                if node is None:
                    outcome, depth = ('virtual' if ns < 0 else 'missing'), 0
                    break
            else:
                if node in path:
                    cycles += 1
                    outcome, depth = 'cycle', None
                else:
                    outcome, depth = resolved.get(node, ('page', 0))
            for pid in reversed(path):
                if depth is not None:
                    depth += 1
                resolved[pid] = outcome, depth
        counts, main, lengths = Counter(), Counter(), Counter()
        for pid, (outcome, depth) in resolved.items():
            counts[outcome] += 1
            if pid in self.main:
                main[outcome] += 1
            if depth is not None:
                lengths[depth] += 1
        return dict(matched_targets=self.matched, sql_fragment_rows=self.fragments, destinations=dict(counts),
                    main_destinations=dict(main), acyclic_chain_lengths=dict(lengths), distinct_cycles=cycles)
