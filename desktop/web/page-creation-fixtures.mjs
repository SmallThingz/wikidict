// Hand-encoded v1 control envelope for testing the Web reader independently of the Writer.
function word(value) {
  const bytes = Buffer.alloc(4);
  bytes.writeUInt32LE(value);
  return bytes;
}
const byte = value => Buffer.from([value]);
function field(value) {
  const bytes = Buffer.from(value);
  return Buffer.concat([word(bytes.length), bytes]);
}
export function createFormPresentation(control, options = {}) {
  const {presence = 1, inner = 'DPR2', revision = 1, ownerText = '', extraFlags = 0} = options;
  const direction = [null, 'ltr', 'rtl', 'auto'].indexOf(control.direction ?? null);
  const flags = (control.title_label != null ? 1 : 0) | (control.placeholder != null ? 2 : 0) |
    (control.background != null ? 4 : 0) | (control.required ? 8 : 0) | (direction << 4) | extraFlags;
  const span = [Buffer.from([0,0,0]), ...[ownerText,'','','','',''].map(field), byte(presence)];
  if (presence === 1) {
    span.push(field(control.action_url), field(control.button_label), word(control.size_chars), byte(flags));
    for (const key of ['title_label','placeholder','background']) if (control[key] != null) span.push(field(control[key]));
  }
  const paragraph = [Buffer.from([0,0,0]), word(1), ...span, byte(0), field(''), field(''), byte(0)];
  // The old main page places its create control inside a table cell.
  const table = [Buffer.from([12,0,0]),word(0),byte(0),field(''),field(''),
    byte(1),word(0),word(1),word(1),Buffer.from([0,1,0,1,0]),word(1),...span];
  return Buffer.concat([
    Buffer.from('DPRe'), byte(revision), Buffer.from(inner), word(0),
    word(1), byte(2), field('Forms'), word(1), ...(options.cell ? table : paragraph),
    word(0), word(0), word(0), word(0), word(0),
  ]);
}

// Source observations are from /w/index.php?oldid=<revision> on each edition.
// Both Dhivehi revisions share the same form, including the authored background.
const dhivehiCreate = {
  action_url: 'https://dv.wiktionary.org/w/index.php',
  button_label: 'މަޒުމޫނެއް ފައްޓަވާ',
  size_chars: 50, direction: 'rtl', required: true, placeholder: '', background: '#F0F0FF',
};
export const sourceFormCases = [
  {edition:'tiwiktionary', title:'መበገሲ ገጽ', page:1634, revision:9392,
    response_sha256:'36a80b03a0dedb025139224ce9eac4023020ec23933502093713c86ba676272b', control:{action_url:'https://ti.wiktionary.org/w/index.php',
      button_label:'ገጽ ፍጠር',size_chars:50,direction:'ltr',required:true,placeholder:''}},
  {edition:'dvwiktionary', title:'Future Main Page', page:1867, revision:3485,
    response_sha256:'0242d8498714bcf77d4f47cfd9e8b2747b60d453a79f0e7efb4617fb93ef2c99', control:dhivehiCreate},
  {edition:'dvwiktionary', title:'Old Main Page', cell:true, page:1483, revision:3487,
    response_sha256:'3b86d0fa9c6ac7413f4a3ab58a57d3ede3430f8eee654ed87fdd29467af18a00', control:dhivehiCreate},
];
