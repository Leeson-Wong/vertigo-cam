"""Measure the actual encoded phone output independently of the tracker."""
from pathlib import Path
import argparse
import av
import cv2
import numpy as np
from measure_lens import measure

ROOT = Path(__file__).resolve().parent / 'verify'

def timeline(path):
    with av.open(str(path)) as src:
        times = {'video': [], 'audio': []}
        audio = []
        for pkt in src.demux():
            if pkt.size and pkt.stream.type in times:
                times[pkt.stream.type].append(pkt.pts * pkt.time_base)
                if pkt.stream.type == 'audio':
                    audio.append(bytes(pkt))
    return times, audio

def compare(paths, output):
    a, b = [cv2.VideoCapture(str(p)) for p in paths]
    try:
        with av.open(str(output), 'w') as dst:
            out = dst.add_stream('libx264',rate=30)
            out.width, out.height = 1080, 960
            out.pix_fmt = 'yuv420p'
            out.options = {'crf':'16','preset':'veryfast'}
            for _ in range(int(a.get(cv2.CAP_PROP_FRAME_COUNT))):
                pair = []
                for cap in (a,b):
                    ok, frame = cap.read()
                    assert ok
                    pair.append(cv2.resize(frame,(540,960),interpolation=cv2.INTER_AREA))
                dst.mux(out.encode(av.VideoFrame.from_ndarray(np.hstack(pair),format='bgr24')))
            dst.mux(out.encode(None))
    finally:
        a.release()
        b.release()

def check(clip, centers, pair=False, threshold=115):
    paths = [ROOT / (clip+s+'.mp4') for s in ('','-phone')]
    orig, stable = [timeline(p) for p in paths]
    assert orig[1] == stable[1] and len(orig[1]), 'AAC mismatch'
    for k in orig[0]:
        ts, dest = orig[0][k], stable[0][k]
        assert len(ts)==len(dest)
        delta = max(abs(s-d) for s,d in zip(ts,dest))
        print(k, len(ts), 'max timestamp difference ms', float(delta)*1000)
        assert delta < .001
    metrics = []
    for path,center in zip(paths,centers):
        rows = measure(str(path),*center,threshold,outline=True)
        assert len(rows)==len(orig[0]['video'])
        np.savetxt(path.with_name(path.stem+'-outline'+str(threshold)+'.csv'),rows,fmt='%.4f',
                   delimiter=',', header='time,x,y,w,h')
        print(path.name, 'x/y range px', np.ptp(rows[:,1:3],axis=0))
        dims = rows[:,3:5]
        error = (dims / np.median(dims[:30],axis=0)-1)*100
        print('width/height error % min, max, p95 absolute',error.min(axis=0).round(2),
              error.max(axis=0).round(2),np.percentile(abs(error),95,axis=0).round(2))
        metrics.append((np.ptp(rows[:,1]),np.percentile(abs(error[:,0]),95)))
    if clip == 'Dolly_1797847536078':
        # Acceptance check on this private fixture only. Other subjects and
        # framing modes need their own landmarks and error budget.
        assert metrics[1][0] < .2 * metrics[0][0], metrics
        assert metrics[1][1] < .65 * metrics[0][1], metrics
    if pair:
        compare(paths, ROOT/(clip+'-phone-pair.mp4'))

if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--clip',default='Dolly_1797847536078')
    p.add_argument('--centers',type=int,nargs=4,default=[512,972,546,965])
    p.add_argument('--threshold',type=int,default=115)
    p.add_argument('--pair',action='store_true')
    args = p.parse_args()
    check(args.clip,[args.centers[:2],args.centers[2:]],args.pair,args.threshold)
