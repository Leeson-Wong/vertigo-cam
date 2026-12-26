"""Replay local portrait clips with simulated zoom feedback (no device writes)."""
import json
from pathlib import Path
import subprocess
import sys
import cv2
import numpy as np
from test_tracking import run

ROOT = Path(__file__).resolve().parent
CASES = [
    ('Dolly_1797843392187', 'm2-auto.log', .435, .452, 6),
    ('Dolly_1797844738866', 'm2-round2.log', .508, .365, 7.5),
    ('Dolly_1797844694765', 'm2-round2.log', .548, .412, None),
]
RANGE_CASES = [
    ('Dolly_1797845821817', 'm2-round3.log', .603, .331, 9),
    ('Dolly_1797845857944', 'm2-round3.log', .450, .532, None),
    ('Dolly_1797845890365', 'm2-round3.log', .548, .434, 5.17),
]


def exchange(node, **data):
    node.stdin.write(json.dumps(data) + '\n')
    node.stdin.flush()
    return json.loads(node.stdout.readline())


def simulate(node, case, priority, delay=4, initial=None, high=2.5):
    clip, log, x, y, near = case
    factor, zoom = exchange(node, start=True, clip=clip, log=log, priority=priority, delay=delay, time=0,
                            initial=initial, high=high)
    ref_factor = factor
    x, y = .5 + (x-.5)*factor, .5 + (y-.5)*factor
    cap = cv2.VideoCapture(str(ROOT / 'verify' / (clip + '.mp4')))
    expected = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    samples = []
    try:
        while True:
            ok, frame = cap.read()
            if not ok:
                break
            t = cap.get(cv2.CAP_PROP_POS_MSEC)/1000
            gray = cv2.cvtColor(cv2.resize(frame, (720,1280)),cv2.COLOR_BGR2GRAY)
            # Reproject to the predicted camera zoom about the optical center.
            # Pixels beyond the recorded field of view are unavailable.
            warp = cv2.getRotationMatrix2D((360,640),0,factor)
            view = cv2.warpAffine(gray,warp,(720,1280),borderMode=cv2.BORDER_REPLICATE)
            r = run(view,x,y) if not samples else run(view)
            if r is None:
                break
            samples.append([t,factor,zoom,*r])
            factor, zoom = exchange(node,patch=r.tolist(),time=t+1/30)
    finally:
        cap.release()
    a = np.array(samples)
    print(clip,priority,len(a),'/',expected,'weak',sum(a[:,6]<.8), 'min zoom',round(min(a[:,2]),3))
    if len(a) != expected:
        raise AssertionError('Lost at frame '+str(len(a)))
    if near:
        # Independent darkness measurement on input video, transformed by
        # the change in zoom. Do not score the tracker using its own estimate.
        dims = np.loadtxt(ROOT / 'verify' / (clip+'-compare.csv'),delimiter=',')[:,3:5]
        delta = (dims*a[:,1,None]/(ref_factor*np.median(dims[:30],axis=0))-1)*100
        print('width / height error (%), near',delta[round(near*30)].round(2),
              'min',delta.min(axis=0).round(2),'max',delta.max(axis=0).round(2))
    return a


if __name__ == '__main__':
    with subprocess.Popen(['node',str(ROOT/'replay_zoom.mjs'),'--feedback'],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding='utf8') as controller:
        try:
            compare = '--range' in sys.argv
            for case in RANGE_CASES if compare else CASES:
                for priority in ('宽度优先', '均衡') if case[-1] and not compare else ('宽度优先',):
                    result = simulate(controller,case,priority,initial=2.2 if compare else None,
                                      high=3.25 if compare else 2.5)
                    path = ROOT/'verify'/f'{case[0]}-{priority}-simulation.csv'
                    np.savetxt(path,result,fmt='%.6f',delimiter=',',header='time,relative_zoom,zoom,x,y,scale,fit,w,h')
        finally:
            controller.stdin.close()
