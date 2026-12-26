"""Regression test for the exact tracking core, on synthetic frames and optional portrait clips."""
import argparse
import ctypes as ct
import os
from pathlib import Path
import cv2
import numpy as np

if os.environ.get('MINGW_BIN'):
    dll_dir = os.add_dll_directory(os.environ['MINGW_BIN'])
lib = ct.CDLL(str(Path(__file__).resolve().parent / 'verify' / 'libtrack_test.dll'))
lib.track_frame.argtypes = [ct.c_void_p, ct.c_int, ct.c_int, ct.c_int, ct.c_float, ct.c_float, ct.c_void_p]


def run(frame, x=-1., y=-1.):
    landscape = cv2.rotate(frame, cv2.ROTATE_90_COUNTERCLOCKWISE)
    h, w = landscape.shape
    buf = np.pad(landscape, ((0, 0), (0, 16)), constant_values=127)
    out = np.zeros(6, np.float32)
    ok = lib.track_frame(buf.ctypes.data, w, h, buf.strides[0], x, y, out.ctypes.data)
    return out if ok else None


def synthetic():
    blank = np.full((640, 360), 122, np.uint8)
    assert run(blank, .4, .5) is None
    base = np.random.default_rng(7).integers(25, 221, (128, 72), np.uint8)
    base = cv2.resize(base, (360, 640), interpolation=cv2.INTER_CUBIC)
    assert run(base, .4, .5) is not None
    errors = []
    for t in np.linspace(0, 2*np.pi, 180):
        scale = 1 + .45*np.sin(t)
        dx, dy = 45*np.sin(t*2), 70*np.sin(t)
        transform = cv2.getRotationMatrix2D((144, 320), 12*np.sin(t), scale)
        transform[:, 2] += [dx, dy]
        frame = cv2.warpAffine(base, transform, (360, 640), borderMode=cv2.BORDER_REFLECT)
        r = run(frame)
        assert r is not None, t
        errors.append([abs(r[0]*360 - 144 - dx), abs(r[1]*640 - 320 - dy), abs(r[2]/scale-1)])
    worst = np.max(errors, axis=0)
    print('max x/y error (px), relative scale error', worst)
    assert np.all(worst < [2, 2, .025])
    # Short occlusion freezes the output rather than resetting scale or center.
    last = r
    for _ in range(8):
        r = run(blank)
        assert r is not None and r[3] == 0 and np.array_equal(r[:3], last[:3])
    r = run(base)
    assert r is not None and r[3] > .9 and abs(r[2]-1) < .01
    for _ in range(12):
        r = run(blank)
        assert r is None or r[3] == 0
    assert r is None and run(base) is None
    assert run(base, .6, .4) is not None
    # A different textured scene must not silently become the new target.
    for _ in range(12):
        r = run(cv2.flip(base, 1))
        assert r is None or r[3] == 0
    assert r is None
    assert run(base, .5, .5) is not None
    for shift in range(0, 275, 3):
        r = run(cv2.warpAffine(base, np.float32([[1, 0, shift], [0, 1, 0]]), (360, 640)))
        if r is None:
            break
    assert r is None and shift >= 145, shift
    print("occlusion, reselection, unrelated scene and exit passed")

    # An oblique surface can get narrower and taller with no net area change.
    start = run(base, .5, .5)
    for stretch in np.linspace(-.001, .16, 50):
        w, h = np.exp(-stretch), np.exp(stretch)
        matrix = np.float32([[w, 0, 180*(1-w)], [0, h, 320*(1-h)]])
        r = run(cv2.warpAffine(base, matrix, (360, 640)))
        assert r is not None and abs(r[2] - 1) < .01
        assert np.allclose(r[4:] / start[4:], [w, h], atol=.01)
    print("independent horizontal and vertical scale passed")


def replay(path, x, y, csv=None):
    cap = cv2.VideoCapture(path)
    assert cap.isOpened()
    i = 0
    rows = []
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        gray = cv2.cvtColor(cv2.resize(frame, (720, 1280)), cv2.COLOR_BGR2GRAY)
        r = run(gray, x, y) if i == 0 else run(gray)
        if r is None:
            print('lost', i)
            break
        if i % 30 == 0:
            print(i, r.round(3))
        rows.append(r)
        i += 1
    print('tracked frames', i, 'of', int(cap.get(cv2.CAP_PROP_FRAME_COUNT)))
    if csv:
        np.savetxt(csv, rows, delimiter=',', fmt='%.6f', header='x,y,scale,fit,width,height')
    cap.release()


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('clip', nargs='?')
    parser.add_argument('x', type=float, nargs='?', default=.5)
    parser.add_argument('y', type=float, nargs='?', default=.5)
    parser.add_argument('--csv', help='Save measured patch values for replay_zoom.mjs')
    args = parser.parse_args()
    if args.clip:
        replay(args.clip, args.x, args.y, args.csv)
    else:
        synthetic()
