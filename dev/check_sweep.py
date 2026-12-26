"""Estimate adjacent-frame magnification and optical-center shifts on a fixed rig."""
import cv2
import numpy as np
import sys
from pathlib import Path

cv2.setNumThreads(3)
path = Path(sys.argv[1])
cap = cv2.VideoCapture(str(path))
prev = None
rows = []
while True:
    ok, frame = cap.read()
    if not ok:
        break
    t = cap.get(cv2.CAP_PROP_POS_MSEC) / 1000
    gray = cv2.cvtColor(cv2.resize(frame, (405, 720), interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2GRAY)
    if prev is not None:
        p = cv2.goodFeaturesToTrack(prev, 260, .003, 9)
        q, st, err = cv2.calcOpticalFlowPyrLK(prev, gray, p, None, winSize=(23,23), maxLevel=3)
        valid = (st[:,0] != 0) & (err[:,0] < 32)
        x = p[valid,0] - [202.5,360]
        y = q[valid,0] - [202.5,360]
        warp, inliers = cv2.estimateAffinePartial2D(x, y, ransacReprojThreshold=1.25)
        if warp is not None:
            scale = np.hypot(warp[0,0],warp[1,0])
            pred = x@warp[:,:2].T+warp[:,2]
            resid = np.percentile(np.linalg.norm(y-pred,axis=1),85)
            shift = np.linalg.norm(warp[:,2])
            rows.append([t, (t-last)*1000, (scale-1)*100, *warp[:,2],shift,resid,
                         gray.mean()-prev.mean(), cv2.absdiff(gray,prev).mean(), len(x), inliers.mean()])
    prev = gray
    last = t
cap.release()
a = np.array(rows)
print(path, len(a)+1, 'max gap', a[:,1].max(), 'repeated', sum(a[:,8]<.01))
print('time, gap ms, scale delta %, x, y, shift, residual, light diff, diff, pts, fit')
for k in (2,5,6,7):
    print('metric',k, '95,99,max', np.round(np.percentile(abs(a[:,k]), [95,99,100]),3))
    print(a[np.argsort(abs(a[:,k]))[-3:]].round(3))
np.savetxt(path.with_suffix('.motion.csv'),a,fmt='%.6f',delimiter=',')
