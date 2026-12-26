#include "process_clip.h"
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avcodec_videoencoder.h>
#include <multimedia/player_framework/native_avdemuxer.h>
#include <multimedia/player_framework/native_avmuxer.h>
#include <multimedia/player_framework/native_avsource.h>
#include <sys/stat.h>
#include <chrono>
#include <memory>
#include <stdexcept>
#include <string>

namespace tracking {
namespace {
constexpr int W = 1920, H = 1080;

void require(bool ok, const char* msg)
{
    if (!ok) throw std::runtime_error(msg);
}

void check(OH_AVErrCode code, const char* where)
{
    if (code != AV_ERR_OK) throw std::runtime_error(std::string(where) + " " + std::to_string(code));
}

template<class T, class D>
auto owned(T* p, D destroy, const char* name)
{
    require(p != nullptr, name);
    return std::unique_ptr<T, D>(p, destroy);
}

using Format = std::unique_ptr<OH_AVFormat, decltype(&OH_AVFormat_Destroy)>;
int number(OH_AVFormat* format, const char* key, int fallback = -1)
{
    int value;
    return OH_AVFormat_GetIntValue(format, key, &value) ? value : fallback;
}

OH_AVCodecBufferAttr attributes(OH_AVBuffer* buffer)
{
    OH_AVCodecBufferAttr a{};
    check(OH_AVBuffer_GetBufferAttr(buffer, &a), "buffer attributes");
    return a;
}

struct Layout {
    int stride = 0, slice = 0, pixel = 0;
    void read(OH_AVFormat* desc)
    {
        auto info = owned(desc, OH_AVFormat_Destroy, "frame description");
        stride = number(desc, OH_MD_KEY_VIDEO_STRIDE, W);
        slice = number(desc, OH_MD_KEY_VIDEO_SLICE_HEIGHT, H);
        pixel = number(desc, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
        require(stride >= W && stride <= 8192 && slice >= H && slice <= 4096, "frame padding");
        require(pixel == AV_PIXEL_FORMAT_NV12 || pixel == AV_PIXEL_FORMAT_NV21, "expected NV12 or NV21");
    }
    Yuv map(OH_AVBuffer* buffer, int offset = 0) const
    {
        uint8_t* addr = OH_AVBuffer_GetAddr(buffer);
        require(addr && offset >= 0 && OH_AVBuffer_GetCapacity(buffer) - offset >= stride*(slice + H/2),
                "truncated YUV");
        return {addr + offset, stride, slice, pixel == AV_PIXEL_FORMAT_NV21};
    }
};

// Poll the two synchronous codecs on one background worker. Always drain output
// while waiting for input slots, including during the final EOS flush.
class Pipeline {
    OH_AVDemuxer* demux;
    OH_AVMuxer* mux;
    OH_AVCodec* decoder;
    OH_AVCodec* encoder;
    OH_AVBuffer* audio;
    int videoIn, audioIn, videoOut, audioOut;
    Stabilizer stabilizer;
    Layout source, target;
    bool inputDone = false, decodeDone = false, audioDone = false, finished = false;
    int compressed = 0, frames = 0;
    int64_t audioTime = -1;
    using Clock = std::chrono::steady_clock;
    Clock::time_point deadline;
    void tick(bool advanced)
    {
        if (advanced) deadline = Clock::now() + std::chrono::seconds(5);
        else require(Clock::now() < deadline, "codec timeout");
    }

    void copyAudio(int64_t until)
    {
        while (!audioDone && audioTime <= until) {
            check(OH_AVDemuxer_ReadSampleBuffer(demux, audioIn, audio), "read AAC");
            auto a = attributes(audio);
            audioDone = a.flags & AVCODEC_BUFFER_FLAGS_EOS;
            if (!audioDone && a.size > 0) {
                check(OH_AVMuxer_WriteSampleBuffer(mux, audioOut, audio), "mux AAC");
                audioTime = a.pts;
            }
        }
    }

    bool drain(int timeout)
    {
        uint32_t index;
        auto status = OH_VideoEncoder_QueryOutputBuffer(encoder, &index, timeout);
        if (status == AV_ERR_TRY_AGAIN_LATER || status == AV_ERR_STREAM_CHANGED) return false;
        check(status, "encoded output");
        auto buf = OH_VideoEncoder_GetOutputBuffer(encoder, index);
        auto attr = attributes(buf);
        // LAP-AL10 reports a nonzero buffer size on the final EOS notification.
        // The last actual image has already been emitted with its own timestamp.
        finished = attr.flags & AVCODEC_BUFFER_FLAGS_EOS;
        if (!finished && attr.size > 0) {
            check(OH_AVMuxer_WriteSampleBuffer(mux, videoOut, buf), "mux AVC");
            copyAudio(attr.pts);
        }
        check(OH_VideoEncoder_FreeOutputBuffer(encoder, index), "free encoded");
        return true;
    }

    void encode(OH_AVBuffer* in, OH_AVCodecBufferAttr attr)
    {
        uint32_t index;
        for (;;) {
            auto s = OH_VideoEncoder_QueryInputBuffer(encoder, &index, 0);
            if (s != AV_ERR_TRY_AGAIN_LATER) {
                check(s, "encoder slot");
                break;
            }
            tick(drain(2000));
        }
        auto out = OH_VideoEncoder_GetInputBuffer(encoder, index);
        OH_AVCodecBufferAttr next{};
        next.pts = attr.pts;
        if (in) {
            auto src = source.map(in, attr.offset);
            auto dst = target.map(out);
            Crop crop;
            require(stabilizer.update({src.data,W,H,src.stride}, crop), "lost subject");
            render(src,dst,W,H,crop);
            next.size = target.stride * (target.slice + H/2);
            frames++;
        } else {
            next.flags = AVCODEC_BUFFER_FLAGS_EOS;
        }
        check(OH_AVBuffer_SetBufferAttr(out, &next), "raw frame");
        check(OH_VideoEncoder_PushInputBuffer(encoder, index), "encode");
    }

    bool feed()
    {
        uint32_t index;
        auto status = OH_VideoDecoder_QueryInputBuffer(decoder, &index, 0);
        if (status == AV_ERR_TRY_AGAIN_LATER) return false;
        check(status, "decoder slot");
        auto buf = OH_VideoDecoder_GetInputBuffer(decoder, index);
        check(OH_AVDemuxer_ReadSampleBuffer(demux, videoIn, buf), "read AVC");
        auto a = attributes(buf);
        inputDone = a.flags & AVCODEC_BUFFER_FLAGS_EOS;
        // A key frame may carry SPS/PPS and be marked CODEC_DATA as well.
        if (a.size > 0 && !inputDone) compressed++;
        check(OH_VideoDecoder_PushInputBuffer(decoder, index), "decode");
        return true;
    }

    bool receive(int timeout)
    {
        uint32_t index;
        auto status = OH_VideoDecoder_QueryOutputBuffer(decoder, &index, timeout);
        if (status == AV_ERR_TRY_AGAIN_LATER) return false;
        if (status == AV_ERR_STREAM_CHANGED) {
            source.read(OH_VideoDecoder_GetOutputDescription(decoder));
            return true;
        }
        check(status, "decoded output");
        auto buf = OH_VideoDecoder_GetOutputBuffer(decoder, index);
        auto attr = attributes(buf);
        decodeDone = attr.flags & AVCODEC_BUFFER_FLAGS_EOS;
        if (!decodeDone && attr.size > 0) {
            if (!source.stride) source.read(OH_VideoDecoder_GetOutputDescription(decoder));
            encode(buf, attr);
        }
        check(OH_VideoDecoder_FreeOutputBuffer(decoder,index), "free decoded");
        if (decodeDone) encode(nullptr, attr);
        return true;
    }
public:
    Pipeline(OH_AVDemuxer* reader, OH_AVMuxer* writer, OH_AVCodec* dec, OH_AVCodec* enc, OH_AVBuffer* a,
             int vi, int ai, int vo, int ao, Mark mark)
        : demux(reader), mux(writer), decoder(dec), encoder(enc), audio(a), videoIn(vi), audioIn(ai),
          videoOut(vo), audioOut(ao), stabilizer(mark) {}

    int run()
    {
        target.read(OH_VideoEncoder_GetInputDescription(encoder));
        tick(true);
        while (!finished) {
            bool progress = drain(decodeDone ? 3000 : 0);
            if (!decodeDone) {
                if (!inputDone) progress |= feed();
                progress |= receive(progress ? 0 : 2000);
            }
            tick(progress);
        }
        copyAudio(INT64_MAX);
        if (!frames || compressed != frames) {
            throw std::runtime_error("decode count " + std::to_string(compressed) + "/" + std::to_string(frames));
        }
        return frames;
    }
};

// The encoder can emit standalone parameter sets, so count samples in the
// finished MP4 rather than counting encoder buffers as displayed frames.
void verifyVideo(int fd, int expected)
{
    struct stat st{};
    require(fstat(fd,&st) == 0 && st.st_size > 0, "empty MP4");
    auto src = owned(OH_AVSource_CreateWithFD(fd, 0, st.st_size), OH_AVSource_Destroy, "verify MP4");
    auto reader = owned(OH_AVDemuxer_CreateWithSource(src.get()), OH_AVDemuxer_Destroy, "verify demux");
    auto info = owned(OH_AVSource_GetSourceFormat(src.get()), OH_AVFormat_Destroy, "verify tracks");
    int id = -1;
    for (int i = 0; i < number(info.get(), OH_MD_KEY_TRACK_COUNT); i++) {
        auto f = owned(OH_AVSource_GetTrackFormat(src.get(), i), OH_AVFormat_Destroy, "verify format");
        if (number(f.get(), OH_MD_KEY_TRACK_TYPE) == MEDIA_TYPE_VID) id = i;
    }
    require(id >= 0, "no video");
    check(OH_AVDemuxer_SelectTrackByID(reader.get(),id), "verify track");
    auto sample = owned(OH_AVBuffer_Create(4*1024*1024), OH_AVBuffer_Destroy, "verify buffer");
    int count = 0;
    for (;;) {
        check(OH_AVDemuxer_ReadSampleBuffer(reader.get(),id,sample.get()), "verify sample");
        auto a = attributes(sample.get());
        if (a.flags & AVCODEC_BUFFER_FLAGS_EOS) break;
        if (a.size > 0) count++;
    }
    if (count != expected) {
        throw std::runtime_error("MP4 count " + std::to_string(count) + "/" + std::to_string(expected));
    }
}
}

int processClip(int input, int output, Mark mark)
{
    struct stat st{};
    require(fstat(input,&st) == 0 && st.st_size > 0, "source file");
    auto src = owned(OH_AVSource_CreateWithFD(input, 0, st.st_size), OH_AVSource_Destroy, "open source");
    auto reader = owned(OH_AVDemuxer_CreateWithSource(src.get()), OH_AVDemuxer_Destroy, "demuxer");
    auto fmt = owned(OH_AVSource_GetSourceFormat(src.get()), OH_AVFormat_Destroy, "source format");
    Format video(nullptr, OH_AVFormat_Destroy), audio(nullptr, OH_AVFormat_Destroy);
    int vi = -1, ai = -1, vo = -1, ao = -1;
    for (int i = 0; i < number(fmt.get(),OH_MD_KEY_TRACK_COUNT); ++i) {
        auto track = owned(OH_AVSource_GetTrackFormat(src.get(), i), OH_AVFormat_Destroy, "track");
        int type = number(track.get(),OH_MD_KEY_TRACK_TYPE);
        if (type == MEDIA_TYPE_VID) { video = std::move(track); vi = i; }
        if (type == MEDIA_TYPE_AUD) { audio = std::move(track); ai = i; }
    }
    require(video && audio && number(video.get(),OH_MD_KEY_WIDTH) == W &&
            number(video.get(),OH_MD_KEY_HEIGHT) == H &&
            number(video.get(),OH_MD_KEY_ROTATION) == 90, "expected portrait 1080p");
    check(OH_AVDemuxer_SelectTrackByID(reader.get(),vi), "select video");
    check(OH_AVDemuxer_SelectTrackByID(reader.get(),ai), "select audio");
    auto aac = owned(OH_AVBuffer_Create(65536), OH_AVBuffer_Destroy, "AAC buffer");
    auto mux = owned(OH_AVMuxer_Create(output,AV_OUTPUT_FORMAT_MPEG_4), OH_AVMuxer_Destroy, "MP4 muxer");
    auto mime = OH_AVCODEC_MIMETYPE_VIDEO_AVC;
    auto encFmt = owned(OH_AVFormat_CreateVideoFormat(mime,W,H), OH_AVFormat_Destroy, "AVC format");
    OH_AVFormat_SetLongValue(encFmt.get(),OH_MD_KEY_BITRATE,16000000);
    OH_AVFormat_SetDoubleValue(encFmt.get(),OH_MD_KEY_FRAME_RATE,30.0);
    OH_AVFormat_SetIntValue(encFmt.get(),OH_MD_KEY_I_FRAME_INTERVAL,1000);
    check(OH_AVMuxer_SetRotation(mux.get(),90), "rotation");
    check(OH_AVMuxer_AddTrack(mux.get(),&vo,encFmt.get()), "video track");
    check(OH_AVMuxer_AddTrack(mux.get(),&ao,audio.get()), "audio track");
    auto dec = owned(OH_VideoDecoder_CreateByMime(mime), OH_VideoDecoder_Destroy, "decoder");
    auto enc = owned(OH_VideoEncoder_CreateByMime(mime), OH_VideoEncoder_Destroy, "encoder");
    OH_AVFormat_SetIntValue(video.get(),OH_MD_KEY_ROTATION,0);
    for (auto f : {video.get(),encFmt.get()}) {
        OH_AVFormat_SetIntValue(f, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
        OH_AVFormat_SetIntValue(f, OH_MD_KEY_ENABLE_SYNC_MODE,1);
    }
    check(OH_VideoDecoder_Configure(dec.get(),video.get()), "decoder config");
    check(OH_VideoEncoder_Configure(enc.get(),encFmt.get()), "encoder config");
    check(OH_VideoDecoder_Prepare(dec.get()), "decoder prepare");
    check(OH_VideoEncoder_Prepare(enc.get()), "encoder prepare");
    check(OH_AVMuxer_Start(mux.get()), "mux start");
    check(OH_VideoEncoder_Start(enc.get()), "encoder start");
    check(OH_VideoDecoder_Start(dec.get()), "decoder start");
    int count = Pipeline(reader.get(),mux.get(),dec.get(),enc.get(),aac.get(),vi,ai,vo,ao,mark).run();
    check(OH_AVMuxer_Stop(mux.get()), "finish MP4");
    mux.reset();
    OH_VideoDecoder_Stop(dec.get());
    OH_VideoEncoder_Stop(enc.get());
    verifyVideo(output, count);
    return count;
}
}
