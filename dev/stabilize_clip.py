"""Render with the app's C++ tracker, crop and YUV interpolator. Requires PyAV and NumPy."""
from pathlib import Path
import os
import ctypes as ct
import numpy as np
import av
import cv2

DIR = Path(__file__).resolve().parent / 'verify'
if os.environ.get('MINGW_BIN'):
    dll_dir = os.add_dll_directory(os.environ['MINGW_BIN'])
lib = ct.CDLL(str(DIR/'stabilize_test.dll'))
lib.begin_take.argtypes = [ct.c_float]*4 + [ct.c_int]
lib.begin_take.restype = None
lib.process_frame.argtypes = [ct.c_void_p, ct.c_void_p, ct.c_int, ct.c_int, ct.c_void_p]

def stream(out, width, height, time_base):
    s = out.add_stream('libx264', rate=30)
    s.width, s.height = width, height
    s.pix_fmt = 'yuv420p'
    s.options = {'crf':'16','preset':'veryfast'}
    s.codec_context.time_base = time_base
    return s

def encode(out, s, bgr, frame):
    f = av.VideoFrame.from_ndarray(bgr, format='bgr24')
    f.pts, f.time_base = frame.pts, frame.time_base
    out.mux(s.encode(f))

def render(clip, mark):
    lib.begin_take(*mark)
    rects = []
    with av.open(str(DIR/(clip+'.mp4'))) as src, av.open(str(DIR/(clip+'-stable.mp4')), 'w') as out, \
            av.open(str(DIR/(clip+'-pair.mp4')), 'w') as pair:
        video = src.streams.video[0]
        dst = stream(out, video.height, video.width, video.time_base)
        compare = stream(pair, 1080, 960, video.time_base)
        audio = out.add_stream_from_template(src.streams.audio[0])
        for packet in src.demux():
            if packet.stream.type == 'audio':
                if packet.size:
                    packet.stream = audio
                    out.mux(packet)
                continue
            for f in packet.decode():
                assert f.rotation == -90
                yuv = np.ascontiguousarray(f.to_ndarray(format='nv12'))
                dst_yuv = np.empty_like(yuv)
                rect = np.zeros(3,np.float32)
                if not lib.process_frame(yuv.ctypes.data,dst_yuv.ctypes.data,f.width,f.height,rect.ctypes.data):
                    raise RuntimeError(f'lost at frame {len(rects)}')
                assert np.all(rect[:2]>=0) and np.all(rect[:2]+rect[2]<=1.00001)
                rects.append(rect)
                raw, stable = [cv2.rotate(cv2.cvtColor(buf,cv2.COLOR_YUV2BGR_NV12),cv2.ROTATE_90_CLOCKWISE)
                               for buf in (yuv,dst_yuv)]
                encode(out,dst,stable,f)
                side = np.hstack([cv2.resize(a,(540,960),interpolation=cv2.INTER_AREA) for a in (raw,stable)])
                encode(pair,compare,side,f)
        assert len(rects) == video.frames
        out.mux(dst.encode(None))
        pair.mux(compare.encode(None))
    np.savetxt(DIR/(clip+'-crop.csv'), rects, delimiter=',', fmt='%.7f')
    print(clip,len(rects),'kept linear fraction',np.percentile(np.array(rects)[:,2],[0,50,100]))

if __name__ == '__main__':
    # First reliable logged position in the recording, original tap and width priority.
    render('Dolly_1797847536078', (.498,.516,.538,.509,1))
