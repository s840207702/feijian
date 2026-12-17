#pragma once
#include <functional>

#include "common.h"

/// yunjing ocr：读图上的字，每张图一行 JSON（见 ocr.cpp）。
void runOcr(const std::vector<std::string>& paths, const std::function<void(const std::string&)>& say);
