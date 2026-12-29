import {linkStates} from './missing-figure.js';

const sides=['top','right','bottom','left'];
const fontSize=scale=>'calc(var(--wikidict-normal-body-size) * '+scale+')';

// A live figure may move across a viewport boundary without the entry being
// reopened. A detached entry must release every media-query listener.
function mediaOwner(states,apply) {
  const name='wikidict-missing-media';
  if(!customElements.get(name)) {
    customElements.define(name,class extends HTMLElement {
      connectedCallback() {
        for(const query of this.queries) query.addEventListener('change',this.refresh);
        this.refresh();
      }
      disconnectedCallback() {
        for(const query of this.queries) query.removeEventListener('change',this.refresh);
      }
    });
  }
  const owner=document.createElement(name);
  owner.queries=states.map(s=>matchMedia('(max-width: '+s.max_width_px+'px)'));
  owner.refresh=()=>apply(owner,states.findLast((_,i)=>owner.queries[i].matches));
  return owner;
}

function assignPaint(link,paint,legacy,length) {
  if(!link) return;
  link.classList.add('compiled-figure-link');
  if(legacy) {link.classList.add('compiled-vector-new-link');return;}
  for(const state of linkStates) {
    link.style.setProperty('--figure-'+state,paint[state].foreground);
    link.style.setProperty('--figure-'+state+'-line',paint[state].underline?'underline':'none');
  }
  const o=paint.focus_outline;
  link.style.setProperty('--figure-focus',o?length(o.width)+' solid '+o.color.value:'none');
  if(o) {
    link.style.setProperty('--figure-radius',length(o.radius));
    link.style.setProperty('--figure-offset',length(o.offset,true));
  }
  if(paint.underline_on_focus) link.classList.add('compiled-figure-focus-underline');
}

// Keep the whole observed label box inside its action, not just its text.
export function prepareMissingLabel(value,labelFragment,{length,edges,color,border,labelSize}) {
  const layout=value.table_caption_layout,missing=value.missing_content;
  const label=document.createElement('span');
  label.className='compiled-missing-label';
  label.style.width=length(missing.width);
  label.style.lineHeight=length(missing.line_height);
  if(labelSize) label.style.fontSize=labelSize;
  label.style.background=color(value.image_background,'var(--bg)');
  label.style.border=border(value.image_border);
  edges(label,'margin',value.image_insets);
  const link=labelFragment.querySelector('a');
  if(link) {
    label.append(...link.childNodes);
    link.append(label);
    if(layout?.missing_link_paint||missing.link_paint)
      assignPaint(link,layout?.missing_link_paint,missing.link_paint,length);
  }else {
    label.append(labelFragment);
    labelFragment.append(label);
  }
  return label;
}

export function missingTableFigureView(value,labelFragment,captionFragment,{length,edges,color,border,labelSize}) {
  const layout=value.table_caption_layout;
  const frame=document.createElement('figure');
  frame.className='compiled-missing-figure';
  frame.style.background=color(value.frame_background,'var(--surface)');
  if(value.frame_min_width) frame.style.minWidth=length(value.frame_min_width);
  const caption=document.createElement('figcaption');
  const before=document.createElement('span');
  before.setAttribute('aria-hidden','true');
  const image=labelFragment.querySelector('img');
  const link=labelFragment.querySelector('a');
  let badge;
  if(value.missing_content)prepareMissingLabel(value,labelFragment,{length,edges,color,border,labelSize});
  else if(link&&image){
    link.style.position='relative';
    image.style.verticalAlign='middle';
    image.style.background=color(value.image_background,'var(--bg)');
    image.style.border=border(value.image_border);
    edges(image,'margin',value.image_insets);
    const svg='http://www.w3.org/2000/svg';
    badge=document.createElementNS(svg,'svg');
    badge.setAttribute('aria-hidden','true');badge.setAttribute('viewBox','0 0 11 15');
    badge.style.cssText='position:absolute;pointer-events:none;overflow:hidden';
    for(const d of ['M1.509 1.865h10.99v7.919H1.509z','M-1.499 6.868h5.943v4.904h-5.943z']){
      const path=document.createElementNS(svg,'path');
      path.setAttribute('fill','#fff');path.setAttribute('stroke','#000');path.setAttribute('d',d);badge.append(path);
    }
    link.append(badge);
  }
  for(const side of sides) {
    for(const [element,edge] of [[frame,layout.table_border[side]],[caption,layout.caption_border[side]]]) {
      const [kind]=Object.keys(edge),line=edge[kind];
      element.style.setProperty('border-'+side,line.width?length(line.width)+' '+kind+' '+color(line.color,'var(--muted)'):kind);
    }
  }
  edges(caption,'padding',value.caption_padding);
  caption.style.background=color(value.caption_background,'var(--surface)');
  caption.style.color=color(value.caption_foreground,'var(--fg)');
  caption.style.fontSize=fontSize(value.caption_font_scale);
  caption.style.lineHeight=length(value.caption_line_height);
  if(value.caption_text_align) caption.style.textAlign=value.caption_text_align;
  if(layout.caption_link_paint) for(const anchor of captionFragment.querySelectorAll('a'))
    assignPaint(anchor,layout.caption_link_paint,false,length);
  caption.append(before,captionFragment);
  const media=mediaOwner(layout.viewport_states,(owner,state)=>{
    const {wrapper,media,caption_before:space}=state??layout;
    frame.style.cssFloat=wrapper.float_side??'none';
    frame.style.clear=wrapper.clear??'none';
    for(const side of sides) {
      const margin=wrapper.margin_values?.[side],v=margin?.length??wrapper.margins?.[side];
      frame.style.setProperty('margin-'+side,margin?.auto?'auto':v?length(v):'0px');
    }
    if(badge){
      const mark=media.after,focus=media.focus_outline;
      image.style.maxWidth='calc('+media.max_width.percent+'% - '+length(media.max_width.subtract)+')';
      badge.style.display=mark.paint?'block':'none';
      badge.style.width=length(mark.width);badge.style.height=length(mark.height);
      badge.style.right=length(mark.inset);badge.style.bottom=length(mark.bottom,true);
      badge.style.filter=mark.paint?.invert?'invert(1)':'none';
      const outline=()=>{link.style.outline=focus&&link.matches(':focus-visible')?length(focus.width)+' solid '+focus.color.value:'';};
      link.onfocus=link.onblur=outline;
      link.style.outlineOffset=focus?length(focus.offset,true):'';
      link.style.borderRadius=focus?length(focus.radius):'';
      outline();
    }
    const strut=media.strut;
    owner.lang=strut.language;owner.dir=strut.direction;
    owner.style.fontSize=fontSize(strut.font_scale);
    owner.style.fontStyle=strut.italic?'italic':'normal';
    owner.style.fontWeight=strut.bold?'bold':'normal';
    owner.style.fontFamily=strut.code?'monospace':'inherit';
    owner.style.fontFeatureSettings=strut.font_features==='seven_on'?'"liga","clig","kern","ccmp","dist","mark","mkmk"':'normal';
    before.hidden=!space;
    if(space) {
      before.style.cssFloat=space.float_side;before.style.width=length(space.width.length);
      before.style.height=length(space.height);before.style.margin='0';
      if(space.margins) edges(before,'margin',space.margins);
    }
  });
  media.append(labelFragment);
  media.refresh();
  frame.append(media,caption);
  return frame;
}
