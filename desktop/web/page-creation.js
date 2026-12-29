const textEncoder = new TextEncoder();
const sourceScript = /^https:\/\/([a-z0-9]+(?:-[a-z0-9]+)*)\.wiktionary\.org\/w\/index\.php$/;
const invalid = () => { throw Error('Invalid compiled page-creation control'); };

function label(value, allowEmpty) {
  return typeof value === 'string' && (allowEmpty || value.length > 0) &&
    value.length <= 512 && textEncoder.encode(value).length <= 512 &&
    !/[\u0000-\u001f\u007f<>]/u.test(value);
}

export function validateCreateControl(span) {
  const control = span.inputbox_create;
  if (!control || span.kind !== 'text' || (span.role ?? 'normal') !== 'normal' ||
      span.text || span.trail || span.target || span.explanation || span.classes ||
      span.direction || span.language || span.font_scale_basis && span.font_scale_basis !== 'context') invalid();
  for (const key of ['target_fragment','tooltip','foreground','background','font_scale','font_features',
    'font_family','link_paint','inline_style','image','ruby','inline_padding_group','inline_action_group',
    'inline_box_group','audio_control','clipped_absolute']) {
    if (span[key] != null) invalid();
  }
  for (const key of ['bold','italic','code','small','superscript','subscript','strike','underline']) {
    if (span[key]) invalid();
  }
  if (typeof control.action_url !== 'string' || control.action_url.length > 2048 ||
      sourceScript.exec(control.action_url)?.[0] !== control.action_url ||
      typeof control.required !== 'boolean' ||
      (control.direction != null && !['ltr', 'rtl', 'auto'].includes(control.direction)) ||
      !label(control.button_label, false) || !Number.isInteger(control.size_chars) ||
      control.size_chars < 1 || control.size_chars > 256 ||
      (control.title_label != null && !label(control.title_label, false)) ||
      (control.placeholder != null && !label(control.placeholder, true)) ||
      (control.background != null && (typeof control.background !== 'string' ||
        control.background.length !== 7 || !/^#[\da-f]{6}$/i.test(control.background)))) invalid();
  return control;
}

export function pageCreationForm(span, edition) {
  const control = validateCreateControl(span);
  if (edition && (!/^[a-z0-9]+(?:[-_][a-z0-9]+)*wiktionary$/.test(edition) ||
      control.action_url !== 'https://' + edition.slice(0, -10).replaceAll('_', '-') + '.wiktionary.org/w/index.php')) invalid();
  const form = document.createElement('form');
  form.className = 'compiled-page-creation';
  form.method = 'get';
  form.action = control.action_url;
  form.target = '_blank';
  form.rel = 'noopener noreferrer';
  if (control.background) form.style.backgroundColor = control.background;
  const edit = document.createElement('input');
  edit.type = 'hidden';
  edit.name = 'action';
  edit.value = 'edit';
  const title = document.createElement('input');
  title.type = 'text';
  title.name = 'title';
  title.size = control.size_chars;
  title.required = control.required;
  if (control.direction) title.dir = control.direction;
  title.setAttribute('aria-label', control.title_label || control.button_label);
  if (control.placeholder != null) title.placeholder = control.placeholder;
  const create = document.createElement('input');
  create.type = 'submit';
  create.name = 'create';
  create.value = control.button_label;
  form.append(edit, title, create);
  return form;
}
