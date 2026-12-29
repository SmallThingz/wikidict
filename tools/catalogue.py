"""Index the pinned release's compressed WikiBlob ranges for both readers."""
from hashlib import sha256
from pathlib import Path
from sys import argv
from struct import unpack
from zipfile import ZipFile, ZIP_DEFLATED

def index(folder):
    rows = []
    archives = {}
    for row in (folder / 'languages.tsv').read_text().splitlines()[1:]:
        edition, code, name, member, titles, *_ = row.split('\t')
        if edition not in archives:
            archives[edition] = ZipFile(next(folder.glob(edition+'wiktionary-*.zip')))
        archive = archives[edition]
        info = archive.getinfo(member)
        assert info.compress_type == ZIP_DEFLATED and not info.extra
        archive.fp.seek(info.header_offset + 26)
        offset = info.header_offset + 30 + sum(unpack("<HH", archive.fp.read(4)))
        digest = sha256()
        with archive.open(info) as stream:
            while chunk := stream.read(1<<20):
                digest.update(chunk)
        rows.append((-int(titles), f'{Path(archive.filename).name}\t{offset}\t{info.compress_size}\t{info.file_size}\t{digest.hexdigest()}\t{name} ({code} → {edition})'))
    print('WikiDict/1')
    for _, line in sorted(rows):
        print(line)

if __name__ == '__main__':
    index(Path(argv[1]))
