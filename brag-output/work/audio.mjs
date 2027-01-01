import {writeFileSync} from 'node:fs';
const SR=44100,N=SR*20,L=new Float32Array(N),R=new Float32Array(N),send=new Float32Array(N);
const hz=m=>440*Math.pow(2,(m-69)/12);
let seed=7;const rnd=()=>((seed=(seed*16807)%2147483647)/1073741823.5)-1;
function add(t,dur,fn,gain,pan=0,rev=0){const s=Math.round(t*SR),n=Math.round(dur*SR);
  for(let i=0;i<n&&s+i<N;i++){const x=i/SR,v=fn(x)*gain*Math.min(1,x/.004)*Math.min(1,(dur-x)/.02);
    L[s+i]+=v*(1-pan*.5);R[s+i]+=v*(1+pan*.5);send[s+i]+=v*rev;}}
const sin=(f,x)=>Math.sin(2*Math.PI*f*x);
const kick=t=>add(t,.28,x=>Math.sin(2*Math.PI*(48*x+70*(1-Math.exp(-x*30))/30))*Math.exp(-x*12),.5);
let lp=0;const hat=(t,g=.05)=>{let p=0;add(t,.06,x=>{const n=rnd(),h=n-p;p=n;return h*Math.exp(-x*70)},g,.3)};
const clap=t=>{let a=0;add(t,.16,x=>{const n=rnd();a+=.35*(n-a);return a*Math.exp(-x*26)},.22,-.15,.5)};
const pluck=(t,m,g=.09,pan=0)=>add(t,.45,x=>(sin(hz(m),x)+.3*sin(hz(m)*2,x)*Math.exp(-x*14))*Math.exp(-x*9),g,pan,.45);
const pad=(t,ms,d,g=.028)=>ms.forEach((m,i)=>add(t,d,x=>(sin(hz(m),x)+sin(hz(m)*1.004,x))*Math.min(1,x/.25)*Math.min(1,(d-x)/.25),g,i-1,.35));
const bass=(t,m,d=.22)=>add(t,d,x=>(sin(hz(m),x)+.25*sin(hz(m)*2,x))*Math.exp(-x*5),.17);
// Am - F - C - G, one bar (2s) each
const CH=[[57,60,64],[53,57,60],[55,60,64],[55,59,62]],ROOT=[33,29,36,31];
for(let bar=0;bar<10;bar++){const t=bar*2,c=bar%4;if(t>=17.5)break;pad(t,CH[c],Math.min(2,17.5-t),bar<1?.022:.028);}
for(let b=6;b<35;b++){const t=b*.5,c=Math.floor(t/2)%4;kick(t);hat(t+.25);if(b%2)clap(t);bass(t,ROOT[c]);bass(t+.25,ROOT[c]+12,.18);}
const ARP=[0,1,2,1];
for(let i=24;i<140;i++){const t=i*.125;if(t<6||i%2)continue;const c=Math.floor(t/2)%4;pluck(t,CH[c][ARP[(i/2)%4]]+12,.05,(i%4?-.4:.4));}
// hook words
[[0,45],[.5,52],[1,57]].forEach(([t,m])=>{kick(t);pluck(t,m,.16);pluck(t,m+12,.08)});
[64,69].forEach((m,i)=>pluck(1.5+i*.125,m,.09));
// reveal
pluck(3,69,.11);pluck(3.125,72,.1);pluck(3.25,76,.1);kick(3);
// typing + taps
for(let i=0;i<3;i++)hat(7+i*.125,.07);
[7.5,9.25].forEach(t=>pluck(t,81,.08));
// tickets printing
[10.5,11,11.5].forEach((t,k)=>{for(let i=0;i<6;i++)hat(t+i*.0625,.06);pluck(t+.375,[69,72,76][k],.1);});
// bill request bell
[[15.75,81],[16,88]].forEach(([t,m])=>{pluck(t,m,.12);pluck(t,m-12,.05)});
// outro
kick(17.5);pad(17.5,[45,57,60,64,69],2.5,.03);bass(17.5,33,1.6);[69,72,76,81].forEach((m,i)=>pluck(17.5+i*.125,m,.1));
// echo space
const D=Math.round(.375*SR);const wet=new Float32Array(N);
for(let i=D;i<N;i++)wet[i]=(send[i-D]+wet[i-D]*.35)*.8;
let peak=0;for(let i=0;i<N;i++){const f=Math.min(1,(N-i)/(SR*.6));L[i]=(L[i]+wet[i]*.35)*f;R[i]=(R[i]+wet[i]*.35)*f;peak=Math.max(peak,Math.abs(L[i]),Math.abs(R[i]));}
const b=Buffer.alloc(44+N*4);b.write('RIFF',0);b.writeUInt32LE(36+N*4,4);b.write('WAVEfmt ',8);b.writeUInt32LE(16,16);b.writeUInt16LE(1,20);b.writeUInt16LE(2,22);
b.writeUInt32LE(SR,24);b.writeUInt32LE(SR*4,28);b.writeUInt16LE(4,32);b.writeUInt16LE(16,34);b.write('data',36);b.writeUInt32LE(N*4,40);
for(let i=0;i<N;i++){b.writeInt16LE(L[i]/peak*.89*32767|0,44+i*4);b.writeInt16LE(R[i]/peak*.89*32767|0,46+i*4);}
writeFileSync('music.wav',b);
