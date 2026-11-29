import assert from 'node:assert/strict';

// Prospective controlled-browser checks. The caller owns the bounded fixture,
// resource route, viewport and teardown. No dated source or runtime claim here.
export async function verifyTableVideoPolicyOff(page,{filename,requests}){
  const figure=page.locator('figure.compiled-video-table'),video=figure.locator(':scope > span.compiled-video-table-holder > video');
  assert.equal(await figure.count(),1);assert.equal(await video.count(),1);
  assert.equal(await figure.locator(':scope > figcaption').count(),1);
  assert.equal(await figure.locator('.compiled-figure-image,.compiled-video-control').count(),0);
  await video.focus();
  assert.equal(await figure.getByRole('button',{name:'Load video',exact:true}).isDisabled(),true);
  const action=figure.getByRole('link',{name:filename,exact:true});
  assert.equal(await action.count(),1);assert.match(await action.getAttribute('href'),/^https:\/\/[a-z0-9-]+\.wiktionary\.org\/wiki\/File%3A/);
  assert.equal(await video.evaluate(v=>v.controls&&!v.autoplay&&v.paused&&v.preload==='none'),true);
  for(const key of ['src','poster'])assert.equal(await video.getAttribute(key),null);
  assert.equal(requests.length,0);
  assert.equal(await figure.locator('.compiled-video-reader-actions').evaluate(v=>getComputedStyle(v).position),'fixed');
}
export async function verifyTableVideoBands(page){
  const figure=page.locator('figure.compiled-video-table'),caption=figure.locator(':scope > figcaption');
  const identity=await figure.getAttribute('data-table-video'),text=await caption.textContent();
  for(const width of [640,639,640]){
    await page.setViewportSize({width,height:800});
    const selected=await figure.evaluate(f=>{
      const h=f.querySelector(':scope > span'),v=h.querySelector('video'),c=f.querySelector(':scope > figcaption');
      const fs=getComputedStyle(f),hs=getComputedStyle(h),vs=getComputedStyle(v),cs=getComputedStyle(c),before=getComputedStyle(c,'::before');
      return {band:f.dataset.videoBand,display:fs.display,collapse:fs.borderCollapse,float:fs.cssFloat,clear:fs.clear,
        holder:hs.display,holderPosition:hs.position,mediaMax:vs.maxWidth,mediaFit:vs.objectFit,
        caption:cs.display,side:cs.captionSide,beforeContent:before.content,beforeDisplay:before.display,
        htmlWidth:v.getAttribute('width'),htmlHeight:v.getAttribute('height')};
    });
    assert.equal(selected.band,width<=639?'narrow':'wide');
    assert.equal(selected.display,'table');assert.equal(selected.collapse,'collapse');
    assert.equal(selected.float,width<=639?'none':'right');assert.equal(selected.clear,'right');
    assert.equal(selected.holder,'inline');assert.equal(selected.holderPosition,'static');
    assert.equal(selected.mediaMax,'100%');assert.equal(selected.mediaFit,'fill');
    assert.equal(selected.caption,'table-caption');assert.equal(selected.side,'bottom');
    assert.equal(selected.beforeContent,width<=639?'none':'""');assert.equal(selected.beforeDisplay,width<=639?'none':'block');
    assert.equal(selected.htmlWidth,'250');assert.equal(selected.htmlHeight,'141');
    assert.equal(await figure.getAttribute('data-table-video'),identity);assert.equal(await caption.textContent(),text);
  }
}
export async function verifyTableVideoExplicitLoad(page,{control,requests,waitHeld,release}){
  const figure=page.locator('figure.compiled-video-table'),video=figure.locator(':scope > span > video');
  await video.focus();await page.keyboard.press('Enter');await waitHeld();
  assert.equal(await figure.getAttribute('data-media-state'),'loading');
  assert.equal(await video.getAttribute('src'),null);assert.equal(await video.getAttribute('poster'),null);
  await release();await page.waitForFunction(()=>document.querySelector('figure.compiled-video-table')?.dataset.mediaState==='ready');
  assert.equal(await video.evaluate(v=>v.paused&&!v.autoplay&&v.preload==='none'),true);
  assert.equal(await figure.locator('.compiled-video-control,.compiled-figure-image').count(),0);
  const allowed=new Set([...control.sources.map(v=>v.url.split('#')[0]),control.poster_url]);
  assert(requests.length>=2);assert(requests.every(url=>allowed.has(url)));
  // HTML dimensions and source-fragment clipping remain distinct from CSS
  // table/media sizing. Do not replace auto width with a fixed 250px assertion.
  assert.equal(await video.getAttribute('width'),String(control.width_px));
  assert.equal(await video.getAttribute('height'),String(control.height_px));
  assert(Math.abs(await video.evaluate(v=>v.currentTime)-control.observed.start_ms/1000)<=.05);
}
