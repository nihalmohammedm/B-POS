// usage: node render.mjs stills t1,t2,...   |   node render.mjs video
import {spawn} from 'node:child_process';
import {writeFileSync,mkdirSync,rmSync} from 'node:fs';
import path from 'node:path';
const dir=path.dirname(new URL(import.meta.url).pathname).replace(/%20/g,' ');
const prof=path.join(dir,'chrome-profile');
const chrome=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--remote-debugging-port=0',
  `--user-data-dir=${prof}`,'--allow-file-access-from-files','--hide-scrollbars','--window-size=1920,1080','about:blank']);
const port=await new Promise(res=>chrome.stderr.on('data',d=>{const m=/ws:\/\/127\.0\.0\.1:(\d+)/.exec(d);if(m)res(m[1])}));
const tabs=await (await fetch(`http://127.0.0.1:${port}/json`)).json();
const ws=new WebSocket(tabs.find(x=>x.type==='page').webSocketDebuggerUrl);
await new Promise(r=>ws.onopen=r);
let id=0;const wait=new Map();
ws.onmessage=e=>{const m=JSON.parse(e.data);wait.get(m.id)?.(m)};
const send=(method,params={})=>new Promise(r=>{wait.set(++id,r);ws.send(JSON.stringify({id,method,params}))});
const ev=async expression=>{const r=await send('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true});
  if(r.result.exceptionDetails)throw new Error(JSON.stringify(r.result.exceptionDetails));return r.result.result.value};
await send('Emulation.setDeviceMetricsOverride',{width:1920,height:1080,deviceScaleFactor:1,mobile:false});
await send('Page.navigate',{url:'file://'+encodeURI(path.join(dir,'video.html'))});
await new Promise(r=>setTimeout(r,1500));
await ev('window.ready');
const frame=async t=>{await ev(`render(${t});new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r)))`);
  return Buffer.from((await send('Page.captureScreenshot',{format:'png'})).result.data,'base64')};
if(process.argv[2]==='stills'){
  mkdirSync(path.join(dir,'stills'),{recursive:true});
  for(const t of process.argv[3].split(','))writeFileSync(path.join(dir,'stills',`t${t}.png`),await frame(+t));
}else{
  const ff=spawn('ffmpeg',['-y','-loglevel','error','-f','image2pipe','-framerate','30','-i','-','-c:v','libx264','-crf','17','-pix_fmt','yuv420p',path.join(dir,'silent.mp4')],{stdio:['pipe','inherit','inherit']});
  for(let f=0;f<600;f++){if(!ff.stdin.write(await frame(f/30)))await new Promise(r=>ff.stdin.once('drain',r));}
  ff.stdin.end();await new Promise(r=>ff.on('close',r));
}
ws.close();chrome.kill();await new Promise(r=>chrome.on('close',r));rmSync(prof,{recursive:true,force:true});process.exit(0);
