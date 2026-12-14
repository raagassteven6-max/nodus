import {splitIntoChunks} from './chunker.mjs';
const O='o',D='d';
const sent=(n,t)=>Array.from({length:n},(_,i)=>`${t} sentence ${i+1} states a distinct fact about the topic.`).join(' ');
const show=(title,ch)=>{console.log('\n## '+title);ch.forEach(c=>console.log(`#${c.ordinal} p${c.page_start} heading=${JSON.stringify(c.heading_path)} len=${c.content.length} starts=${JSON.stringify(c.content.slice(0,50))} ends=${JSON.stringify(c.content.slice(-40))}`));};

// T1: markdown, section A text fills the buffer, then heading B arrives
const md=['# Alpha',sent(30,'Alpha'),'## Beta',sent(6,'Beta'),'## Gamma',sent(6,'Gamma')].join('\n\n');
const t1=splitIntoChunks(md,O,D); show('T1 markdown: does chunk text match its heading?',t1);
let wrong=0; for(const c of t1){ const first=/^(Alpha|Beta|Gamma)/m; const m=c.content.match(/(Alpha|Beta|Gamma) sentence/); if(m && c.heading_path && !c.heading_path.includes(m[1]) ) wrong++; }
console.log('T1 chunks whose heading_path disagrees with the text they hold:',wrong,'of',t1.length);

// T2: PDF-like page: all text on one line (pdf.js join), 3 pages
const pdf=[1,2,3].map(p=>`[[PAGE:${p}]]\n`+sent(40,'Page'+p)).join('\n\n');
const t2=splitIntoChunks(pdf,O,D); show('T2 PDF-like: one blob per page',t2);
console.log('T2 chunks that start or end mid-sentence:',t2.filter(c=>!/[.]$/.test(c.content)||!/^[A-Z]/.test(c.content)).length,'of',t2.length);

// T3: section continues across a page break
const t3=splitIntoChunks('[[PAGE:1]]\n# Methods\n\n'+sent(5,'Methods')+'\n\n[[PAGE:2]]\n'+sent(5,'MethodsCont'),O,D); show('T3 section crossing a page',t3);

// T4: table-like and list-like text
const tbl='Item | Qty | Price\nApples | 3 | 1.50\nPears | 2 | 2.00\n'.repeat(80);
const t4=splitIntoChunks(tbl,O,D); show('T4 table text (pipe rows, no blank lines)',t4);
console.log('T4 chunks starting with the header row:',t4.filter(c=>c.content.startsWith('Item | Qty')).length,'of',t4.length);

// T5: limits
console.log('\nMAX_CHUNKS*CHUNK_CHARS =',1200*2200,'chars (extractor cap is 5,000,000)');
try{ splitIntoChunks('word '.repeat(3_000_000),O,D);}catch(e){console.log('T5 3M-char text:',e.message);}
// T6: determinism + timing
const big=sent(8000,'Big'); const t0=performance.now(); splitIntoChunks(big,O,D); console.log('T6 ~500k chars chunk time ms:',(performance.now()-t0).toFixed(1));
