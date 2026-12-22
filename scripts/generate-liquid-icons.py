#!/usr/bin/env python3
"""Build the liquid finishes (Coal, Coal Violet, Night Violet, Frost) as Icon Composer documents.

Needs numpy and Pillow. Previews are rendered by Icon Composer's own exporter.
"""
import json, re, shutil, subprocess
from pathlib import Path
import numpy as np
from PIL import Image

ROOT = Path(__file__).resolve().parents[1] / "AppIcons"
def ramp(cols):
    P=np.array([[int(c[i:i+2],16) for i in(1,3,5)] for c in cols])/255.
    P=P**2.2
    def f(v):
        v=np.clip(v,0,1)*(len(P)-1);i=np.minimum(v.astype(int),len(P)-2);t=(v-i)[...,None];t=t*t*(3-2*t)
        return P[i]*(1-t)+P[i+1]*t
    return f
def liquid(cols,seed,scale=2.6,n=1024,bias=1.35,gain=1):
    r=np.random.default_rng(seed);y,x=np.mgrid[0:n,0:n]/n-.5
    a,b=x*scale,y*scale
    for k in range(5):
        ph=r.uniform(0,6.28,4);an=r.uniform(0,6.28);c,s=np.cos(an),np.sin(an);amp=.75/(1+.45*k);fr=1.25*1.28**k
        u,w=a*c-b*s,a*s+b*c
        u,w=u+amp*np.sin(w*fr+ph[0])+.25*amp*np.sin(w*fr*1.7+ph[1]),w+amp*np.cos(u*fr+ph[2])+.25*amp*np.cos(u*fr*1.6+ph[3])
        a,b=u*c+w*s,-u*s+w*c
    v=.5+.5*np.sin(a*1.25+.6*np.sin(b))
    v=(.55*v+.45*(np.arcsin(2*v-1)/np.pi+.5))**bias
    sh=.5+.5*np.sin(b*1.5+a*.35+1)
    col=ramp(cols)(v)
    # thin film shading: dark pools and lit folds from the second field
    gy,gx=np.gradient(v+.6*sh,1/n);nz=1/np.sqrt(1+(gx*.09)**2+(gy*.09)**2);lit=(-gx*.09*-.5-gy*.09*-.65+.8)*nz
    col=col*(.50+.62*np.clip(lit,0,1.2)+.18*sh)[...,None]
    col+=(np.clip(lit-.93,0,1)**1.3*1.2)[...,None]*np.clip(col.max(-1,keepdims=True)*2.2,0,1)
    return (np.clip(col*gain,0,1)**(1/2.2)*255).astype('uint8')
P = {
 'coal': ['#060304','#12060a','#260808','#5a1006','#b92c08','#ee6414','#ffb52e','#ffd65a','#63bfa0'],
 'coalviolet': ['#060308','#120618','#2a0a3a','#5a1280','#a8207a','#ea4a2a','#ff9a2e','#ffd070','#b48cf0'],
 'nightviolet': ['#04040d','#0a0a22','#15144a','#2f2590','#6040d0','#9a7cf0','#d8ccfa','#f0a8d8','#e0508a'],
 'frost': ['#05070c','#0d121c','#1c2638','#38486a','#6c82ac','#a8bcdc','#eef4fc','#c8b8f0','#8468cc'],
}
V="M 289,258 H 410 Q 420,258 424,270 L 551,574 Q 560,599 568,576 Q 590,444 596,278 Q 596,258 616,258 H 728 Q 752,258 748,282 Q 708,553 531,785 Q 512,810 501,785 L 270,285 Q 260,258 289,258 Z"
def paint(pal,seed,scale,**k): return Image.fromarray(liquid(P[pal],seed,scale,**k))
def vsvg(fill,s): return f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><path d="{V}" fill="{fill}" transform="translate(512,522) scale({s}) translate(-508,-530)"/></svg>'
def group(f,glass=True,shadow=.4,**k):
    return {"layers":[{"blend-mode":"normal","fill":"none","glass":glass,"hidden":False,"image-name":f,"name":Path(f).stem,"position":{"scale":1.0,"translation-in-points":[0,0]}}],"shadow":{"kind":"neutral","opacity":shadow},"translucency":{"enabled":False,"value":.25},**k}
TOOL="/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
def make(root,name,fill,layers):
    d=Path(root)/f'AppIcon-{name}.icon';shutil.rmtree(d,ignore_errors=True);(d/'Assets').mkdir(parents=True);G=[]
    for fn,content,kw in layers:
        p=d/'Assets'/fn
        p.write_text(content) if isinstance(content,str) else content.save(p)
        G.append(group(fn,**kw))
    (d/'icon.json').write_text(json.dumps({"fill":fill,"groups":G,"supported-platforms":{"squares":"shared"}},indent=2)+'\n');return d
def render(d,out,px=512,rend='Default'):
    r=subprocess.run([TOOL,str(d),'--export-image','--output-file',str(out),'--platform','macOS','--rendition',rend,'--width',str(px),'--height',str(px),'--scale','1'],capture_output=True,text=True)
    if r.returncode or not Path(out).exists(): raise SystemExit(r.stdout + r.stderr)
BK = {"automatic-gradient": "srgb:0.045,0.043,0.050,1"}
def sea(pal, seed, scale=3, **k): return [('v.svg', vsvg('#F2EDE4', 1.05), {}), ('sea.png', paint(pal, seed, scale, **k), {'glass': False, 'shadow': 0})]
# More of the tile stays near black, with dimmer streaks.
DEEP = {'bias': 2.0, 'gain': .66}
# Each finish has its own seed, so no two share a pattern.
ICONS = {'Coal': sea('coal', 6), 'CoalViolet': sea('coalviolet', 185, **DEEP),
         'NightViolet': sea('nightviolet', 206, 4.2, **DEEP), 'Frost': sea('frost', 123, **DEEP)}
if __name__ == '__main__':
    for name, layers in ICONS.items():
        document = make(ROOT, name, BK, layers)
        render(document, ROOT / 'Previews' / (re.sub(r'(?<=[a-z])(?=[A-Z])', ' ', name) + '.png'))
