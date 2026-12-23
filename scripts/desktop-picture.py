"""Draws the desktop picture behind the panel on the website. Needs numpy and pillow."""
import numpy as np
from PIL import Image
W,H=2880,1800
x=np.linspace(0,1,W)[None,:]; y=np.linspace(0,1,H)[:,None]
def hexc(h): return np.array([int(h[i:i+2],16)/255 for i in (1,3,5)])**2.2
def mix(a,b,t): return a*(1-t)+b*t
sm=lambda t:np.clip(t,0,1)**2*(3-2*np.clip(t,0,1))
# base: deep indigo to violet
t=sm(x*0.75+y*0.35-0.1)[...,None]
img=mix(hexc('#0c1033'),hexc('#1e2478'),t)
# folds, back to front: (curve, colour at the crest, colour in the shade, thickness)
folds=[
 (lambda u:0.30-0.34*sm((u-0.30)/0.75)+0.05*np.sin(5.2*u+0.6),'#3b3fd0','#161a66',0.55),
 (lambda u:0.52-0.42*sm((u-0.22)/0.85)+0.06*np.sin(4.4*u+2.1),'#4a55ee','#1b2080',0.50),
 (lambda u:0.70-0.44*sm((u-0.18)/0.9)+0.055*np.sin(4.9*u+3.5),'#3478f6','#17308f',0.48),
 (lambda u:0.86-0.46*sm((u-0.20)/0.95)+0.05*np.sin(4.2*u+4.9),'#2aa0ee','#1546a0',0.46),
 (lambda u:1.02-0.42*sm((u-0.25)/0.95)+0.045*np.sin(4.6*u+0.2),'#4cc9e8','#1767b8',0.5),
]
aa=1.2/H
for i,(f,crest,shade,th) in enumerate(folds):
    c=f(x); d=y-c                      # below the crest is positive
    slope=np.gradient(c[0])*W; cover=np.clip(d/aa+0.5,0,1)[...,None]
    # soft shadow the fold throws on what is behind it
    sh=np.exp(-np.clip(-d,0,None)/0.055)*0.50*(d<0.004); img=img*(1-sh[...,None])
    k=np.clip(d/th,0,1); fall=np.exp(-k*3.6)
    side=0.35+0.65*sm((x-0.12)/0.75)   # light comes from the right, keep the left calm for text
    base=mix(hexc(shade)*0.55,hexc(crest),(fall*side)[...,None])
    rim=np.exp(-np.clip(d,0,None)/0.0045)*(0.15+0.85*sm((x-0.2)/0.6))*np.clip(0.4-slope*0.7,0.1,1)[None,:]
    base=base+rim[...,None]*mix(hexc(crest),np.ones(3),0.55)*0.55
    img=img*(1-cover)+base*cover
# keep the left and top quiet
v=(1-0.45*np.exp(-(x/0.42)**2))*(1-0.25*np.exp(-(y/0.10)**2)); img=img*v[...,None]
img=np.clip(img,0,1)**(1/2.2)
rng=np.random.default_rng(1); img=np.clip(img+rng.normal(0,0.0025,(H,W,1)),0,1)
im=Image.fromarray((img*255).astype('uint8'))
im.resize((2400,1500),Image.LANCZOS).save('site/assets/desktop.webp',quality=82,method=6)
im.crop((900,0,2340,1800)).resize((1000,1250),Image.LANCZOS).save('site/assets/desktop-small.webp',quality=80,method=6)
