#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

constexpr double kPi = 3.14159265358979323846;

/// 参数不对、文件读不了这类能说清楚的错误：打到错误输出，退出码 2（和 Mac 版一样）。
struct UsageError {
  std::string message;
};

/// 其他错误：退出码 1。
struct Failure {
  std::string message;
};

// 程序里的文字一律 UTF-8，碰到 Windows 接口才转成 UTF-16。
std::wstring toWide(const std::string& s);
std::string toUtf8(const std::wstring& s);
std::string lowerExt(const std::string& path);
std::string readFile(const std::string& path);
void writeFile(const std::string& path, const std::string& data);

inline double round3(double x) { return std::round(x * 1000) / 1000; }
