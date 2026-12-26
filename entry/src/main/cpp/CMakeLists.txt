cmake_minimum_required(VERSION 3.16)
project(tracking LANGUAGES CXX)
add_library(tracking SHARED binding.cpp tracker.cpp stabilizer.cpp process_clip.cpp)
target_compile_features(tracking PRIVATE cxx_std_17)
target_compile_options(tracking PRIVATE -O3 -Wall -Wextra -fexceptions)
target_link_libraries(tracking PUBLIC libace_napi.z.so libnative_media_core.so
    libnative_media_codecbase.so libnative_media_avsource.so libnative_media_avdemuxer.so
    libnative_media_avmuxer.so libnative_media_vdec.so libnative_media_venc.so)
