"""Check a portrait MP4 offline. Scale estimates assume a fixed phone and a textured scene."""
import argparse
import cv2
import numpy as np


def inspect(path, start, end):
    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        raise ValueError(f"Cannot open {path}")
    expected = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    print(path, "rotation", cap.get(cv2.CAP_PROP_ORIENTATION_META))
    cv2.setNumThreads(2)
    times, steps, changes = [], [], []
    prev = None
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        times.append(cap.get(cv2.CAP_PROP_POS_MSEC))
        gray = cv2.cvtColor(cv2.resize(frame, (360, 640), interpolation=cv2.INTER_AREA), cv2.COLOR_BGR2GRAY)
        if prev is not None:
            changes.append(cv2.absdiff(prev, gray).mean())
            warp = np.eye(2, 3, dtype=np.float32)
            try:
                score, warp = cv2.findTransformECC(prev, gray, warp, cv2.MOTION_AFFINE,
                                                   (cv2.TERM_CRITERIA_COUNT, 4, 0))
                steps.append(np.sqrt(abs(np.linalg.det(warp[:, :2]))) if score > 0.90 else np.nan)
            except cv2.error:
                steps.append(np.nan)
        prev = gray
    cap.release()
    if len(times) < 2:
        raise ValueError("No decodable video")
    if expected > 0 and expected != len(times):
        raise ValueError(f"Decoded {len(times)} of {expected} frames")
    dt = np.diff(times)
    if np.any(dt <= 0):
        raise ValueError("Non-increasing frame timestamps")
    print(f"{len(times)} frames, {times[-1]/1000:.3f}s to last frame, {1000/dt.mean():.2f} fps,"
          f" max gap {max(dt):.2f} ms, gaps >50 ms: {sum(dt>50)}, identical pairs: {sum(np.array(changes)==0)}")
    t = np.array(times[1:]) / 1000
    valid = (t >= start) & (t <= end)
    zoom = np.array(steps)[valid]
    if zoom.size and np.isfinite(zoom).any():
        print(f"Estimated scale x{np.nanprod(zoom):.3f}, unmeasurable pairs {sum(np.isnan(zoom))},"
              f" peak step {np.nanmax(abs(zoom-1))*100:.2f}%")
        # Exclude the preset's lead and tail via --start/--end when measuring pauses.
        quiet = 0
        longest = 0
        for step, ms in zip(zoom, dt[valid]):
            quiet = quiet + ms if abs(step - 1) < 0.0005 else 0
            longest = max(longest, quiet)
        print(f"Longest near-stationary interval within selection (<0.05% per step): {longest:.1f} ms")
        print("Scale increments per second (%), including lead and tail:")
        print([round(float((np.nanprod(np.array(steps)[(t >= i) & (t < i + 1)]) - 1) * 100), 2)
               for i in range(int(t[-1]) + 1)])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path")
    parser.add_argument("--start", type=float, default=0)
    parser.add_argument("--end", type=float, default=float("inf"))
    args = parser.parse_args()
    inspect(args.path, args.start, args.end)
