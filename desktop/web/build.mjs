import {mkdir,copyFile,readFile,writeFile,appendFile,lstat,mkdtemp,rename,rm} from 'node:fs/promises';
import {join,resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {build} from 'esbuild';

const web=fileURLToPath(new URL('.',import.meta.url)),out=resolve(web,'../build');
const args=process.argv.slice(2),native=args.length!==0;
const [option,directory]=args;
const scheme=/^[a-z][a-z\d+.-]*:/i,drive=/^[a-z]:[\\/]/i;
if(native&&(args.length!==2||option!=='--native-article'||!directory||directory.startsWith('-')||
   /^[\\/]{2}/.test(directory)||(scheme.test(directory)&&!(process.platform==='win32'&&drive.test(directory)))))
  throw Error('Usage: node build.mjs [--native-article <local bindgen directory>]');

const target=join(out,native?'web-native':'web'),name='wikidict_web_native_ui';
const bindings=[name+'.js',name+'_bg.wasm'];
if(native){
  for(const file of bindings)if(!(await lstat(join(directory,file))).isFile())throw Error('Expected local bindgen output: '+file);
  try{await lstat(target);throw Error('Refusing to replace existing '+target);}
  catch(e){if(e.code!=='ENOENT')throw e;}
}
await mkdir(out,{recursive:true});
const stage=native?await mkdtemp(join(out,'.web-native-')):target;
let published=false;
try{
  await mkdir(stage,{recursive:true});
  for(const file of ['index.html','style.css','reader.ttf','Newsreader-OFL.txt'])await copyFile(new URL(file,import.meta.url),join(stage,file));
  const phonosAssets='assets/phonos/';
  await mkdir(join(stage,phonosAssets),{recursive:true});
  for(const file of ['volumeUp.svg','NOTICE.txt']){
    await copyFile(new URL('../../renderer/'+phonosAssets+file,import.meta.url),join(stage,phonosAssets,file));
  }
  const options={absWorkingDir:web,outdir:stage,bundle:true,format:'esm',platform:'browser',target:'es2022',minify:true};
  const disabled={__WIKIDICT_NATIVE_MODE__:'false',__WIKIDICT_NATIVE_ARTICLE__:'undefined'};
  if(!native)await build({...options,entryPoints:['app.js','import-worker.js'],define:disabled});
  else{
    // Remove the stock controls before publication, not after WASM boots.
    const index=join(stage,'index.html'), html=await readFile(index,'utf8');
    const dock=/<nav id="dock" aria-label="Main navigation">[^]*?<\/nav>/g;
    if([...html.matchAll(dock)].length!==1)throw Error('Expected one stock main navigation landmark');
    await writeFile(index,html.replace(dock,'<nav id="dock" aria-label="Main navigation" aria-busy="true" data-native-dock="pending"></nav><p id="dock-status" role="status">Loading navigation…</p>'));
    await appendFile(join(stage,'style.css'),await readFile(join(web,'native-ui/dock.css')));
    const assets=join(stage,'native-article');
    await mkdir(assets);
    for(const file of bindings)await copyFile(join(directory,file),join(assets,file));
    // Validate the exact deployed glue, not a transformed bundle or an earlier input copy.
    // A computed import need not reach onResolve: esbuild either preserves it or expands a glob.
    const {metafile}=await build({absWorkingDir:assets,entryPoints:[bindings[0]],bundle:true,write:false,
      format:'esm',platform:'browser',metafile:true,logOverride:{'unsupported-dynamic-import':'error','empty-glob':'error'},
      plugins:[{name:'standalone-bindgen-glue',setup(b){
        b.onResolve({filter:/.*/},a=>a.kind==='entry-point'?undefined:
          {errors:[{text:'Expected stand-alone wasm-bindgen glue; unexpected dependency: '+a.path}]});
      }}]});
    const inputs=Object.values(metafile.inputs);
    if(inputs.length!==1||inputs[0].imports.length!==0)
      throw Error('Expected a single wasm-bindgen JS module with no dependencies');
    const app=await build({...options,entryPoints:['app.js'],metafile:true,define:{__WIKIDICT_NATIVE_MODE__:'true'},
      inject:[join(web,'native-ui','article-route.mjs'),join(web,'native-ui','dock.mjs'),join(web,'native-ui','results-adapter.mjs'),join(web,'native-ui','word-lists.mjs'),join(web,'native-ui','settings.mjs'),join(web,'native-ui','cards.mjs'),join(web,'native-ui','dictionaries.mjs'),join(web,'native-ui','catalogue.mjs')],
      plugins:[{name:'native-article-only',setup(b){
        b.onResolve({filter:/^\.\/renderer\.js$/},a=>a.importer===join(web,'app.js')?
          {path:join(web,'renderer.js'),sideEffects:false}:undefined);
      }}],
    });
    if(Object.values(app.metafile.outputs).some(o=>o.inputs['renderer.js']?.bytesInOutput))
      throw Error('Legacy article renderer is reachable in the native app');
    await build({...options,entryPoints:['import-worker.js'],define:disabled});
    await rename(stage,target);
    published=true;
  }
}finally{
  if(native&&!published)await rm(stage,{recursive:true,force:true});
}
console.log('Built '+target);
