"""Regression on local device clips. See dev/M2.md for the private fixtures."""
from pathlib import Path

import cv2
import numpy as np

from test_tracking import run

DIR = Path(__file__).resolve().parent / 'verify'


def frames(name):
    cap = cv2.VideoCapture(str(DIR / (name + '.mp4')))
    assert cap.isOpened(), name
    try:
        for _ in range(int(cap.get(cv2.CAP_PROP_FRAME_COUNT))):
            ok, frame = cap.read()
            assert ok
            yield cv2.cvtColor(cv2.resize(frame, (720, 1280)), cv2.COLOR_BGR2GRAY)
    finally:
        cap.release()


def follow(sequence, x, y, blocked=()):
    rows = []
    for i, gray in enumerate(sequence):
        if i in blocked:
            gray = np.full_like(gray, 127)
        patch = run(gray, x, y) if i == 0 else run(gray)
        assert patch is not None, (x, y, i)
        if i in blocked:
            assert patch[3] == 0 and np.array_equal(patch[:3], rows[-1][:3])
        else:
            assert patch[3] >= .8, (x, y, i, patch)
        rows.append(patch)
    return np.array(rows)


def gimbal():
    seq = list(frames('Dolly_1797844694765'))
    assert len(seq) == 388
    # Manually located centers of the silver band in a half-size crop of the
    # 720 x 1280 clip, starting at (160, 330). Allow for changes in perspective.
    idx = [0, 75, 90, 120, 150, 180, 210, 240, 270, 300, 340, 387]
    band = np.array([[105,89],[90,111],[96,135],[86,134],[89,131],[107,116],
                     [112,121],[113,117],[125,109],[102,107],[95,113],[94,106]]) * 2 + [160,330]
    for dx in (-.026, 0, .026):
        for dy in (-.015, 0, .015):
            track = follow(seq, .548+dx, .412+dy)
            pos = track[idx,:2] * [720,1280]
            predicted = pos + (band[0]-pos[0]) * track[idx,2,None]
            error = np.linalg.norm(predicted-band, axis=1)
            print('gimbal', dx, dy, 'peak landmark offset (px)', round(max(error), 1))
            assert max(error) < 30
    baseline = follow(seq, .548, .412)
    for start, length in [(55,3),(66,5),(90,5),(160,8),(212,6),(315,4)]:
        result = follow(seq, .548, .412, range(start, start+length))
        assert np.linalg.norm((baseline[-1,:2]-result[-1,:2])*[720,1280]) < 5
    print('six temporary occlusions passed')


if __name__ == '__main__':
    gimbal()
    for clip, x, y, name, count in [
        ('Dolly_1797842190702', .55, .435, 'cup', 302),
        ('Dolly_1797842190702', .91, .44, 'edge', 302),
        ('Dolly_1797843392187', .435, .452, 'orig', 443),
        ('Dolly_1797844738866', .508, .365, 'cap', 454),
    ]:
        track = follow(frames(clip), x, y)
        assert len(track) == count
        np.savetxt(DIR / (name+'-test.csv'), track, delimiter=',', fmt='%.6f',
                   header='x,y,scale,fit,width,height')
        print(name, len(track), 'frames')
