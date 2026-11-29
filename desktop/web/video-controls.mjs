import assert from 'node:assert/strict';

// Future focused browser controls. The caller owns an actual rendered Entry
// and a bounded controlled route. This helper supplies no source/paint authority.
export async function verifyVideoPolicyOff(page,{filename,requests}){
  const root=page.locator('.compiled-video-control'),video=root.locator('video');
  assert.equal(await root.count(),1);
  assert.equal(await root.getByRole('button',{name:'Load video',exact:true}).isDisabled(),true);
  for(const name of ['src','poster'])assert.equal(await video.getAttribute(name),null);
  assert.equal(await video.getAttribute('preload'),'none');
  assert.equal(await video.evaluate(v=>v.controls&&!v.autoplay&&v.paused),true);
  const file=root.getByRole('link',{name:filename,exact:true});
  assert.equal(await file.count(),1);assert.match(await file.getAttribute('href'),/^https:\/\/[a-z0-9-]+\.wiktionary\.org\/wiki\/File%3A/);
  assert.equal(requests.length,0,'Policy-off render must acquire neither video nor poster');
}
export async function verifyVideoAcquisition(page,{filename,control,waitHeld,release,requests}){
  const root=page.locator('.compiled-video-control'),video=root.locator('video');
  const activate=root.getByRole('button',{name:'Load video',exact:true});
  assert.equal(await activate.isEnabled(),true);
  for(const name of ['src','poster'])assert.equal(await video.getAttribute(name),null);
  assert.equal(requests.length,0);
  const before=await video.boundingBox();
  await activate.focus();await page.keyboard.press('Enter');await waitHeld();
  assert.equal(await root.getAttribute('data-media-state'),'loading');
  assert.equal(await video.getAttribute('src'),null);assert.equal(await video.getAttribute('poster'),null);
  assert.equal(await video.evaluate(v=>v.paused),true);
  await release();
  await page.waitForFunction(()=>document.querySelector('.compiled-video-control')?.dataset.mediaState==='ready');
  assert.equal(await video.evaluate(v=>v.controls&&!v.autoplay&&v.paused&&v.preload==='none'),true,'Load is deliberate, but does not autoplay');
  const after=await video.boundingBox();
  for(const key of ['width','height'])assert(Math.abs(before[key]-after[key])<=.5,key);
  assert.equal(after.width,control.width_px);assert.equal(after.height,control.height_px);
  assert(await video.evaluate(v=>document.activeElement===v));
  const urls=new Set([...control.sources.map(s=>s.url.split('#')[0]),control.poster_url]);
  assert(requests.length>=2);assert(requests.every(url=>urls.has(url)),'No metadata API/current re-resolution');
  assert.equal(await root.getByRole('link',{name:filename,exact:true}).count(),1);
  const actual=await video.evaluate(v=>({start:v.currentTime,src:v.src,poster:v.poster}));
  assert(Math.abs(actual.start-control.observed.start_ms/1000)<=.05);
  assert.match(actual.src,/^blob:/);assert.match(actual.poster,/^blob:/);
  // Real focused media job provides decodable bytes; observed remains a source
  // fragment, not an assertion that this resource ends there.
  await video.focus();await page.keyboard.press('Space');
  await page.waitForFunction(()=>document.querySelector('.compiled-video-control>video')?.paused===false);
  await page.waitForFunction(()=>document.querySelector('.compiled-video-control')?.dataset.mediaState==='ended');
  assert.equal(await video.evaluate(v=>v.paused),true);
  assert(Math.abs(await video.evaluate(v=>v.currentTime)-control.observed.end_ms/1000)<=.05);
  return {before,after,requests:[...requests],requested:control.requested,observed:control.observed};
}
export async function verifyVideoRelease(page,{remove}){
  const video=await page.locator('.compiled-video-control>video').elementHandle();
  assert(video);
  await remove();
  await page.waitForFunction(v=>v.paused&&!v.hasAttribute('src')&&!v.hasAttribute('poster'),video);
}


// The caller supplies real viewport changes. Fractional widths are checked only
// if that driver can actually set a fractional root CSS viewport, not rounded.
export async function verifyVideoResponsive(page,{setViewportCSS,fractional=false}){
  const figure=page.locator('figure[data-video-layout]');assert.equal(await figure.count(),1);
  const original=await figure.elementHandle();
  const owner=()=>figure.evaluate(f=>({
    float:getComputedStyle(f).cssFloat,clear:getComputedStyle(f).clear,
    margins:['Top','Right','Bottom','Left'].map(side=>getComputedStyle(f)['margin'+side]),
    captionParent:f.querySelector('figcaption')?.parentElement===f,
    controlOwner:f.querySelector('.compiled-video-control')?.closest('figure')===f,
    centerWrappers:f.closest('.compiled-figure-center')!==null,
    sheet:[...f.children].find(e=>e.tagName==='STYLE')?.textContent,
  }));
  const results=[];
  for(const width of fractional?[640,639.5,639,638.5,640]:[640,639,640]){
    await setViewportCSS(width);
    const match=await page.evaluate(()=>matchMedia('(max-width:639px)').matches);
    assert.equal(match,width<=639,'Actual root CSS viewport must reach the requested band');
    const state=await owner();
    assert.equal(await figure.evaluate((f,original)=>f===original,original),true,'Keep the same Figure owner across bands');
    assert(state.captionParent&&state.controlOwner&&!state.centerWrappers);
    assert.equal(state.float,width<=639?'none':'right');
    if(width<=639){
      assert.equal(state.margins[0],'0px');assert.equal(state.margins[2],'0px');
      assert.match(state.sheet,/margin-right:auto!important/);assert.match(state.sheet,/margin-left:auto!important/);
    }
    results.push({width,match,...state});
  }
  assert.deepEqual(results[0].margins,results.at(-1).margins,'Wide margins return without doubling');
  assert.equal(results[0].clear,results.at(-1).clear);
  return results;
}
