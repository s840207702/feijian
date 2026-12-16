#pragma once
#include <windows.h>

#include <condition_variable>
#include <deque>
#include <functional>
#include <mutex>
#include <thread>

#include "common.h"

struct Handle {
  HANDLE h = nullptr;
  Handle() = default;
  explicit Handle(HANDLE x) : h(x) {}
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  ~Handle() { close(); }
  void close() {
    if (h && h != INVALID_HANDLE_VALUE) CloseHandle(h);
    h = nullptr;
  }
};

/// 一个子进程（ffmpeg、ffprobe）。自己被关掉时它也跟着关（停止出片时不留下后台进程、不占着半截文件）。
class Child {
 public:
  /// onErr：错误输出每来一行叫一次（在读取线程里）。
  Child(const std::string& exe, const std::vector<std::string>& args, bool feedInput, bool readOutput,
        std::function<void(const std::string&)> onErr = {});
  ~Child();

  /// 读满 n 字节；输出提前结束返回 false。
  bool read(void* dst, size_t n);
  std::string readAll();
  bool write(const void* src, size_t n);
  void closeInput() { in_.close(); }
  /// 等它结束，返回退出码。
  int wait();
  void kill();
  /// 错误输出最后那些行。
  std::string errorText();

 private:
  Handle in_, out_, err_, proc_;
  std::thread errThread_;
  std::mutex m_;
  std::deque<std::string> tail_;
};

/// 找 ffmpeg / ffprobe：先看给的路径，再看自己旁边，最后看 PATH。
std::string findTool(const std::string& name, const std::optional<std::string>& given);
