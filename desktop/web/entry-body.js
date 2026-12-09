// Same distinction as the terminal Reader: an authored display title names
// an entry, but does not supply its body. A followed redirect can return a
// bodyless language entry; the DAL1 source record is not itself one.
export function emptyLanguageBody(entry) {
  return entry.kind==='language' && entry.alias==null && entry.sections?.length===0 &&
    !entry.preamble_spans?.length && !entry.references?.length && !entry.media?.length &&
    !entry.organization?.lexemes?.length && !entry.organization?.other_sections?.length;
}
