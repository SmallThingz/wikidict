#!/usr/bin/env python3
"""Encode and verify a whole corpus using an already compiled native expander.

The output is published only after every indexed page is selected and the blob
verifier passes. Failed/interrupted builds remain in a marked staging directory.
"""

import argparse
import datetime
import json
import re
import subprocess
from pathlib import Path

from audit_checkpoint import file_binding
from build_wiktionaries import inspect_page_index, validate_page_coverage


# Keys shared by the writer's final summary and the deep blob verifier. A
# language page may emit several records, so page counts are not a substitute.
RECORD_COUNTS = frozenset(b'language_blobs language_records thesaurus citations reconstruction rhymes sign_gloss supplemental alias_records'.split())


def counters(line, names):
    values = {}
    for field in line.split():
        key, _, raw = field.partition(b'=')
        if key not in names:
            continue
        key = key.decode('ascii')
        if key in values or not raw.isdigit() or len(raw) > 20 or (value := int(raw)) >= 1 << 64:
            raise ValueError('Invalid or repeated output counter: ' + key)
        values[key] = value
    return values


def encoded_page_counts(log_path):
    pattern = re.compile(rb"^pages=(\d+) main_pages=(\d+)(?:\s|$)")
    summary = None
    with log_path.open("rb") as stream:
        for line in stream:
            match = pattern.match(line)
            if match is None:
                continue
            if summary is not None:
                raise ValueError("Encoder reported multiple corpus summaries")
            pages, main = map(int, match.groups())
            counts = counters(line[match.end():], RECORD_COUNTS | {b'pages_with_diagnostics'})
            diagnostics = counts.pop('pages_with_diagnostics', None)
            if main > pages or (diagnostics is not None and diagnostics > pages):
                raise ValueError("Invalid encoder page counts")
            summary = pages, diagnostics, counts
    return summary or (None, None, {})


def compare_verified_counts(log_path, start, written):
    # Read only the verifier's output: a prefix in the encoder log (including
    # a dictionary diagnostic) cannot witness a verifier result.
    summary = None
    prefix = b'verified compiled blobs: '
    with log_path.open('rb') as stream:
        stream.seek(start)
        for line in stream:
            if line.startswith(prefix):
                if summary is not None:
                    raise ValueError('Verifier reported multiple record summaries')
                summary = counters(line[len(prefix):], RECORD_COUNTS)
                if not summary:
                    raise ValueError('Verifier summary has no record counts')
    if written:
        if summary is None:
            raise ValueError('Missing verifier record counts for encoder output')
        for key, expected in written.items():
            if summary.get(key) != expected:
                raise ValueError(f'Verified {key} differs from encoder: expected {expected}, got {summary.get(key)}')
    return summary


def validate(args):
    staging = args.output.with_name("." + args.output.name + ".building")
    if args.output.exists() or staging.exists():
        raise ValueError("Output and staging directories must not exist")
    args.report.mkdir(parents=True, exist_ok=True)
    log_path = args.report / "full-corpus.log"
    with log_path.open("x") as log:
        staging.mkdir(parents=True)
        marker = staging / ".incomplete"
        marker.write_text("Whole-corpus validation has not passed.\n")
        status = {"state": "running", "stage": "index", "output": str(args.output),
                  "staging": str(staging), "log": str(log_path), "workers": args.workers}

        def report():
            status["updated_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
            (args.report / "status.json").write_text(json.dumps(status, indent=2) + "\n")

        report()
        try:
            index_path = args.expander_root / "page-index.tsv"
            inputs = (args.dump, index_path)
            original = [file_binding(p) for p in inputs]
            def require_original_inputs():
                if [file_binding(p) for p in inputs] != original:
                    raise ValueError("Dump or page index changed during whole-corpus validation")

            index = inspect_page_index(index_path)
            require_original_inputs()
            status.update(expected_pages=index['rows'], page_index_sha256=index['sha256'])
            if not status["expected_pages"]:
                raise ValueError("Empty corpus index")
            status["stage"] = "encode"
            report()
            subprocess.run([str(args.builder), str(args.dump), str(staging),
                            "--expander-root", str(args.expander_root), "--workers", str(args.workers)],
                           stdout=log, stderr=subprocess.STDOUT, check=True)
            log.flush()
            selected, diagnostics, written = encoded_page_counts(log_path)
            if selected != status["expected_pages"]:
                raise ValueError("Encoder did not report the complete indexed corpus")
            # The summary alone cannot distinguish a limited selection or a
            # different same-length index. Check the actual writer's selection.
            require_original_inputs()
            coverage_path = staging / "page-coverage.json"
            if coverage_path.is_symlink() or not coverage_path.is_file():
                raise ValueError("Missing or invalid encoder page coverage")
            coverage_binding = file_binding(coverage_path)
            validate_page_coverage(staging, expected=index)
            status.update(selected_pages=selected, pages_with_diagnostics=diagnostics,
                          verification_scope="whole-index-selection-and-blob-verifier")
            status["stage"] = "verify"
            report()
            # The verifier rejects marked bundles; this directory remains hidden
            # and is never the published output until verification succeeds.
            verifier_start = log.tell()
            marker.unlink()
            subprocess.run([str(args.verifier), str(staging)], stdout=log, stderr=subprocess.STDOUT, check=True)
            log.flush()
            verified = compare_verified_counts(log_path, verifier_start, written)
            status.update(verified_record_counts=verified, compared_writer_counts=written or None)
            require_original_inputs()
            if file_binding(coverage_path) != coverage_binding:
                raise ValueError("Encoder page coverage changed during blob verification")
            if args.output.exists():
                raise ValueError("Output appeared during validation; refusing to replace it")
            staging.rename(args.output)
            status.update(state="passed", stage="complete")
            report()
        except BaseException as error:
            if staging.exists():
                marker.write_text("Whole-corpus validation failed or was interrupted.\n")
            status.update(state="failed", error=str(error))
            report()
            raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("builder", "verifier", "dump", "expander-root", "output", "report"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error("--workers must be positive")
    # Absolute executable paths also handle commands supplied without a slash.
    args.builder = args.builder.resolve()
    args.verifier = args.verifier.resolve()
    validate(args)
