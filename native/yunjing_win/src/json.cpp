#include "json.h"

#include <charconv>
#include <cstring>

namespace {
struct Parser {
  const char* p;
  const char* e;

  [[noreturn]] void bad() { throw UsageError{"方案文件不是正确的 JSON"}; }
  void ws() {
    while (p < e && (*p == ' ' || *p == '\n' || *p == '\r' || *p == '\t')) p++;
  }
  char peek() {
    ws();
    if (p >= e) bad();
    return *p;
  }
  void want(char c) {
    if (peek() != c) bad();
    p++;
  }
  bool word(const char* w) {
    const size_t n = strlen(w);
    if (size_t(e - p) < n || strncmp(p, w, n) != 0) return false;
    p += n;
    return true;
  }
  unsigned hex4() {
    if (e - p < 4) bad();
    unsigned v = 0;
    auto r = std::from_chars(p, p + 4, v, 16);
    if (r.ptr != p + 4) bad();
    p += 4;
    return v;
  }
  static void utf8(std::string& o, unsigned c) {
    if (c < 0x80) {
      o += char(c);
    } else if (c < 0x800) {
      o += char(0xC0 | (c >> 6));
      o += char(0x80 | (c & 63));
    } else if (c < 0x10000) {
      o += char(0xE0 | (c >> 12));
      o += char(0x80 | ((c >> 6) & 63));
      o += char(0x80 | (c & 63));
    } else {
      o += char(0xF0 | (c >> 18));
      o += char(0x80 | ((c >> 12) & 63));
      o += char(0x80 | ((c >> 6) & 63));
      o += char(0x80 | (c & 63));
    }
  }
  std::string str() {
    want('"');
    std::string o;
    while (true) {
      if (p >= e) bad();
      const char c = *p++;
      if (c == '"') return o;
      if (c != '\\') {
        o += c;
        continue;
      }
      if (p >= e) bad();
      switch (*p++) {
        case 'n': o += '\n'; break;
        case 't': o += '\t'; break;
        case 'r': o += '\r'; break;
        case 'b': o += '\b'; break;
        case 'f': o += '\f'; break;
        case '/': o += '/'; break;
        case '\\': o += '\\'; break;
        case '"': o += '"'; break;
        case 'u': {
          unsigned c1 = hex4();
          if (c1 >= 0xD800 && c1 < 0xDC00 && e - p >= 6 && p[0] == '\\' && p[1] == 'u') {
            p += 2;
            c1 = 0x10000 + ((c1 - 0xD800) << 10) + (hex4() - 0xDC00);
          }
          utf8(o, c1);
          break;
        }
        default: bad();
      }
    }
  }
  Json value(int depth) {
    if (depth > 64) bad();
    Json j;
    const char c = peek();
    if (c == '{') {
      j.type = Json::Object;
      p++;
      if (peek() == '}') {
        p++;
        return j;
      }
      while (true) {
        ws();
        std::string k = str();
        want(':');
        j.o[k] = value(depth + 1);
        const char d = peek();
        p++;
        if (d == '}') return j;
        if (d != ',') bad();
      }
    }
    if (c == '[') {
      j.type = Json::Array;
      p++;
      if (peek() == ']') {
        p++;
        return j;
      }
      while (true) {
        j.a.push_back(value(depth + 1));
        const char d = peek();
        p++;
        if (d == ']') return j;
        if (d != ',') bad();
      }
    }
    if (c == '"') {
      j.type = Json::String;
      j.s = str();
      return j;
    }
    if (word("true")) {
      j.type = Json::Bool;
      j.b = true;
      return j;
    }
    if (word("false")) {
      j.type = Json::Bool;
      return j;
    }
    if (word("null")) return j;
    j.type = Json::Number;
    const auto r = std::from_chars(p, e, j.n);
    if (r.ec != std::errc() || r.ptr == p) bad();
    p = r.ptr;
    return j;
  }
};
}  // namespace

Json Json::parse(const std::string& text) {
  Parser ps{text.data(), text.data() + text.size()};
  if (text.rfind("\xEF\xBB\xBF", 0) == 0) ps.p += 3;  // 记事本存的文件开头有 BOM
  Json j = ps.value(0);
  ps.ws();
  if (ps.p != ps.e) ps.bad();
  return j;
}

const Json* Json::get(const std::string& key) const {
  const auto it = o.find(key);
  return it == o.end() || it->second.type == Null ? nullptr : &it->second;
}

std::string jsonNumber(double v) {
  if (v == 0 || !std::isfinite(v)) return "0";
  char buf[40];
  const auto r = std::to_chars(buf, buf + sizeof buf, v);
  return std::string(buf, r.ptr);
}

std::string jsonString(const std::string& s) {
  std::string o = "\"";
  for (const char c : s) {
    switch (c) {
      case '"': o += "\\\""; break;
      case '\\': o += "\\\\"; break;
      case '\n': o += "\\n"; break;
      case '\r': o += "\\r"; break;
      case '\t': o += "\\t"; break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          char b[8];
          snprintf(b, sizeof b, "\\u%04x", c);
          o += b;
        } else {
          o += c;
        }
    }
  }
  return o + "\"";
}
