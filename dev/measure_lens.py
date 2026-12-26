"""Measure the front black lens cap on a bright desk independently of the app tracker."""
import argparse

import cv2
import numpy as np


def run_through(mask, center):
    if not 0 <= center < len(mask) or not mask[center]:
        raise ValueError('Center missed the cap. Check --center and the raw frame.')
    left = np.flatnonzero(~mask[:center])
    right = np.flatnonzero(~mask[center:])
    return (left[-1] + 1 if len(left) else 0, center + right[0] if len(right) else len(mask))


def span(mask, center):
    start, end = run_through(mask, center)
    return end - start


def measure(path, x, y, threshold=75, outline=False):
    cap = cv2.VideoCapture(path)
    rows = []
    try:
        if not cap.isOpened():
            raise ValueError(path)
        while True:
            ok, frame = cap.read()
            if not ok:
                break
            t = cap.get(cv2.CAP_PROP_POS_MSEC) / 1000
            gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
            if outline:
                # The full outline is valid only for a cap isolated on the desk.
                # A fixed-height chord biases the width of very small caps.
                left, top = max(0, x - 220), max(0, y - 185)
                roi = gray[top:y+185, left:x+220]
                _, labels, stats, _ = cv2.connectedComponentsWithStats((roi < threshold).astype(np.uint8))
                patch = labels[y-top-8:y-top+9, x-left-8:x-left+9]
                votes = np.bincount(patch.ravel(), minlength=len(stats))
                votes[0] = 0
                if not votes.max():
                    raise ValueError(f'Missed isolated cap at {t}')
                u, v, w, h = stats[votes.argmax(), :4]
                if u == 0 or v == 0 or u+w >= roi.shape[1] or v+h >= roi.shape[0]:
                    raise ValueError(f'Cap merged with another object or out of range at {t}')
                x, y = left + u + w//2, top + v + h//2
                rows.append([t, x, y, w, h])
                continue
            dark = (gray < threshold).astype(np.uint8)
            mask = cv2.morphologyEx(dark, cv2.MORPH_CLOSE, np.ones((5, 5), np.uint8)) > 0
            # The adjacent cap can touch the upper-left outline. Avoid total connected area.
            top, bottom = run_through(mask[:, x], y)
            y = (top + bottom) // 2
            left, right = run_through(mask[y + 24, :], x)
            x = (left + right) // 2
            heights = [span(mask[:, i], y) for i in range(x - 6, x + 7, 2)]
            widths = [span(mask[j, :], x) for j in range(y + 15, y + 45, 3)]
            rows.append([t, x, y, np.median(widths), np.median(heights)])
        if len(rows) < 30 or len(rows) != int(cap.get(cv2.CAP_PROP_FRAME_COUNT)):
            raise ValueError(f'Incomplete sample, decoded {len(rows)} frames')
    finally:
        cap.release()
    return np.array(rows)


def report(rows):
    width, height = rows[:, 3], rows[:, 4]
    print('frame count', len(rows), 'max interval (ms)', np.diff(rows[:, 0]).max() * 1000)
    print('time,x,y,w,h')
    print(np.round(rows[::30], 2))
    for name, values in [('width', width), ('height', height), ('geometric mean', np.sqrt(width*height))]:
        ref = np.median(values[:30])
        errors = values/ref - 1
        print(name, 'base', ref, 'range', np.round(100*np.array([errors.min(), errors.max()]), 2),
              '95th absolute (%)', round(100*np.percentile(abs(errors), 95), 2), 'outside 8%', sum(abs(errors) > .08))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('clip')
    parser.add_argument('--center', type=int, nargs=2, default=(444, 885), help='Initial x y in portrait pixels')
    parser.add_argument('--threshold', type=int, default=75, help='Dark rim cutoff. Use 115 on both clips when comparing the reflective cap.')
    parser.add_argument('--csv')
    parser.add_argument('--outline', action='store_true', help='Use the whole silhouette of an isolated cap.')
    args = parser.parse_args()
    samples = measure(args.clip, *args.center, args.threshold, args.outline)
    report(samples)
    if args.csv:
        np.savetxt(args.csv, samples, delimiter=',', fmt='%.4f', header='time,x,y,w,h')
