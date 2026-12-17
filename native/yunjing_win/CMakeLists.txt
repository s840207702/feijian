# 运镜小程序的 Windows 版。单独编：cmake -B build -A x64 && cmake --build build --config Release
# 打包时由 app/windows/CMakeLists.txt 带进来一起编，放在 feijian.exe 旁边。
cmake_minimum_required(VERSION 3.14)
project(yunjing_win LANGUAGES CXX)

# 只管这个目录：运行库编进去（单个 exe，不挑电脑）；调试版软件里带的也开优化，不然分析一段录屏要等很久。
foreach(c DEBUG RELEASE PROFILE RELWITHDEBINFO MINSIZEREL)
  set(CMAKE_CXX_FLAGS_${c} "/MT /O2 /DNDEBUG")
endforeach()

add_executable(yunjing
  src/analyze.cpp src/focus.cpp src/json.cpp src/main.cpp src/media.cpp
  src/motion.cpp src/ocr.cpp src/plan.cpp src/process.cpp src/render.cpp src/resample.cpp src/stage.cpp)
target_compile_features(yunjing PRIVATE cxx_std_17)
target_compile_options(yunjing PRIVATE /utf-8 /W4 /EHsc /permissive-)
target_compile_definitions(yunjing PRIVATE UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN)
# 读字用系统的 Windows.Media.Ocr（C++/WinRT，头文件在 Windows SDK 里），链接 windowsapp
# 缩图是纯数值循环，放开浮点重排才能用上 SIMD
set_source_files_properties(src/resample.cpp PROPERTIES COMPILE_OPTIONS "/fp:fast")
target_link_libraries(yunjing PRIVATE d3d11 dxgi d3dcompiler windowscodecs ole32 shell32 windowsapp)
