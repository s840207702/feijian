#pragma once
#include "common.h"

/// 够用的小 JSON：读方案、写方案和预览。
struct Json {
  enum Type { Null, Bool, Number, String, Array, Object } type = Null;
  bool b = false;
  double n = 0;
  std::string s;
  std::vector<Json> a;
  std::map<std::string, Json> o;

  static Json parse(const std::string& text);
  const Json* get(const std::string& key) const;
};

std::string jsonNumber(double v);
std::string jsonString(const std::string& s);
