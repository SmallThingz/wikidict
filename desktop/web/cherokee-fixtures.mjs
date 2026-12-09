// Unchanged retained members shared by the edition and app-route regressions.
import {fileURLToPath} from 'node:url';
import {openPublicationIndex} from './check-edition-publication.mjs';

export const cherokeePins=[
  ['english','a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf',4100,'02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171'],
  ['unclassified','1372a3810da5224a8d1007de41ff5f9bc16030f824f09ed65e954e00a1ade1a6',8928,'ce11146ae96dc59d247d4dbd36b9162eba77d40eb6bba52e936072f75ee3911a'],
  ['aliases','aliases',1088,'bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3'],
];

export async function retainedCherokeeMembers(includeUnclassified=false){
  const root=fileURLToPath(new URL('./testdata/chr-redirect/',import.meta.url)),members=[];
  for(const [id,stem,size,sha256] of cherokeePins){
    if(id==='unclassified'&&!includeUnclassified)continue;
    const file=stem+'.wikblb.xz',{source,index}=await openPublicationIndex(root,file,{size,sha256});
    members.push({id,name:'chrwiktionary-20261001-'+file,source,...index});
  }
  return members;
}
