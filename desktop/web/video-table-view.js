import {validateVideoTableFigure,validateVideoTableLayout,videoTableStyles} from './video-table-layout.js';

export function validateVideoTableWebLayout(layout){
  validateVideoTableLayout(layout);
  for(const state of [layout.table.wide,layout.table.narrow]){
    // CSS generated content has its caption's language; there is no independent
    // lang attribute on ::before. Refuse an unrepresentable independent origin.
    const before=state.caption_before.empty_box;
    if(before&&before.font.metric.language!==state.caption.font.metric.language)
      throw Error('Independent video caption decoration language is unsupported');
  }
}
const mounts=new WeakMap();
export function consumeVideoTableMount(mount,content){
  if(!mount||mounts.get(mount)!==content)throw Error('Table video requires its qualified Figure projection');
  validateVideoTableWebLayout(content.layout);mounts.delete(mount);
}
export function tableVideoFigureView(value,captionView,videoControl){
  validateVideoTableFigure(value);validateVideoTableWebLayout(value.video_content.layout);
  const table=value.video_content.layout.table;
  const frame=document.createElement('figure'),holder=document.createElement('span'),caption=document.createElement('figcaption');
  frame.className='compiled-video-table';holder.className='compiled-video-table-holder';
  frame.append(holder);
  const mount={figure:frame,holder};mounts.set(mount,value.video_content);videoControl(value.video_content,mount);
  const video=mount.video;
  if(!(video instanceof HTMLVideoElement))throw Error('Missing table video control');
  caption.append(captionView());frame.append(caption);
  const identity='table-video-'+(++sequence);frame.dataset.tableVideo=identity;
  const owner='figure[data-table-video="'+identity+'"]',sheet=document.createElement('style');
  const selectors={wrapper:owner,holder:owner+'>span.compiled-video-table-holder',
    media:owner+'>span.compiled-video-table-holder>video',caption:owner+'>figcaption',before:owner+'>figcaption::before'};
  const rules=(state,dark)=>{
    const styles=videoTableStyles(state,dark);
    styles.caption['--wikidict-table-video-caption-ink']=styles.caption.color;
    return Object.entries(styles).map(([part,values])=>
      (dark?':root[data-theme="dark"] ':'')+selectors[part]+'{'+
      Object.entries(values).map(([key,value])=>key+':'+value+'!important').join(';')+'}').join('\n');
  };
  // Wide and narrow are complete states. No common image geometry or wrapper
  // override is merged, and float:none is never mapped to centering.
  sheet.textContent=rules(table.wide,false)+'\n'+rules(table.wide,true)+'\n'+
    '@media (max-width:'+table.max_width_px+'px){'+rules(table.narrow,false)+'\n'+rules(table.narrow,true)+'}';
  frame.append(sheet);
  const query=matchMedia('(max-width:'+table.max_width_px+'px)');
  const attributes=()=>{
    const selected=query.matches?table.narrow:table.wide;
    for(const [element,part]of [[frame,selected.wrapper],[holder,selected.holder],[video,selected.media],[caption,selected.caption]]){
      // CSS direction carries the resolved value without a new HTML dir
      // attribute (which would also introduce a bidi isolation owner).
      element.lang=part.font.metric.language;
    }
    frame.dataset.videoBand=query.matches?'narrow':'wide';
  };
  attributes();query.addEventListener('change',attributes);
  // Lifetime starts only on connection. A never-mounted tree releases its
  // media-query listener on the next microtask; a removed tree releases it too.
  let observer=null;
  const disconnect=()=>{query.removeEventListener('change',attributes);observer?.disconnect();observer=null;};
  queueMicrotask(()=>{
    if(!frame.isConnected){disconnect();return;}
    observer=new MutationObserver(()=>{if(!frame.isConnected)disconnect();});
    observer.observe(document.body,{childList:true,subtree:true});
  });
  return frame;
}
let sequence=0;
