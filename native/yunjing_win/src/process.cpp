#include "process.h"

namespace {
std::string lastError(const char* what) { return std::string(what) + "（错误 " + std::to_string(GetLastError()) + "）"; }

/// Windows 命令行的引号规则。
void appendArg(std::wstring& cmd, const std::wstring& a) {
  if (!cmd.empty()) cmd += L' ';
  if (!a.empty() && a.find_first_of(L" \t\n\v\"") == std::wstring::npos) {
    cmd += a;
    return;
  }
  cmd += L'"';
  size_t slashes = 0;
  for (const wchar_t c : a) {
    if (c == L'\\') {
      slashes++;
      continue;
    }
    cmd.append(c == L'"' ? slashes * 2 + 1 : slashes, L'\\');
    slashes = 0;
    cmd += c;
  }
  cmd.append(slashes * 2, L'\\');
  cmd += L'"';
}

/// 所有子进程放进同一个“作业”，自己一退出系统就把它们关掉。
HANDLE job() {
  static HANDLE j = [] {
    HANDLE h = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (h) SetInformationJobObject(h, JobObjectExtendedLimitInformation, &info, sizeof info);
    return h;
  }();
  return j;
}

void makePipe(Handle& ours, Handle& theirs, bool weRead) {
  SECURITY_ATTRIBUTES sa{sizeof sa, nullptr, TRUE};
  HANDLE r = nullptr, w = nullptr;
  if (!CreatePipe(&r, &w, &sa, 4 << 20)) throw Failure{lastError("建不了管道")};
  ours.h = weRead ? r : w;
  theirs.h = weRead ? w : r;
  SetHandleInformation(ours.h, HANDLE_FLAG_INHERIT, 0);
}
}  // namespace

Child::Child(const std::string& exe, const std::vector<std::string>& args, bool feedInput, bool readOutput,
             std::function<void(const std::string&)> onErr) {
  SECURITY_ATTRIBUTES sa{sizeof sa, nullptr, TRUE};
  Handle cin, cout, cerr;
  if (feedInput) {
    makePipe(in_, cin, false);
  } else {
    cin.h = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, nullptr);
  }
  if (readOutput) {
    makePipe(out_, cout, true);
  } else {
    cout.h = CreateFileW(L"NUL", GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, nullptr);
  }
  makePipe(err_, cerr, true);

  std::wstring cmd;
  appendArg(cmd, toWide(exe));
  for (const auto& a : args) appendArg(cmd, toWide(a));

  // 只把这三个句柄交给它，别的（例如另一个 ffmpeg 的管道、自己的输出）不带过去
  HANDLE give[] = {cin.h, cout.h, cerr.h};
  SIZE_T size = 0;
  InitializeProcThreadAttributeList(nullptr, 1, 0, &size);
  std::vector<char> buf(size);
  STARTUPINFOEXW si{};
  si.StartupInfo.cb = sizeof si;
  si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
  si.StartupInfo.hStdInput = cin.h;
  si.StartupInfo.hStdOutput = cout.h;
  si.StartupInfo.hStdError = cerr.h;
  si.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(buf.data());
  if (!InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size) ||
      !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, give, sizeof give, nullptr, nullptr)) {
    throw Failure{lastError("准备子进程失败")};
  }
  PROCESS_INFORMATION pi{};
  const BOOL ok = CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, TRUE,
                                 CREATE_NO_WINDOW | CREATE_SUSPENDED | EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr,
                                 &si.StartupInfo, &pi);
  DeleteProcThreadAttributeList(si.lpAttributeList);
  if (!ok) throw Failure{lastError(("打不开 " + exe).c_str())};
  proc_.h = pi.hProcess;
  if (job()) AssignProcessToJobObject(job(), pi.hProcess);
  ResumeThread(pi.hThread);
  CloseHandle(pi.hThread);

  errThread_ = std::thread([this, onErr] {
    std::string line;
    char b[4096];
    DWORD got = 0;
    auto flush = [&] {
      if (line.empty()) return;
      if (onErr) onErr(line);
      std::lock_guard<std::mutex> g(m_);
      tail_.push_back(line);
      if (tail_.size() > 12) tail_.pop_front();
      line.clear();
    };
    while (ReadFile(err_.h, b, sizeof b, &got, nullptr) && got) {
      for (DWORD i = 0; i < got; i++) {
        if (b[i] == '\n' || b[i] == '\r') {
          flush();
        } else {
          line += b[i];
        }
      }
    }
    flush();
    if (onErr) onErr("");  // 空行：说完了
  });
}

Child::~Child() {
  kill();
  if (errThread_.joinable()) errThread_.join();
}

void Child::kill() {
  in_.close();
  if (proc_.h && WaitForSingleObject(proc_.h, 0) == WAIT_TIMEOUT) TerminateProcess(proc_.h, 1);
}

bool Child::read(void* dst, size_t n) {
  char* p = static_cast<char*>(dst);
  while (n) {
    DWORD got = 0;
    if (!ReadFile(out_.h, p, DWORD(std::min<size_t>(n, 1 << 24)), &got, nullptr) || !got) return false;
    p += got;
    n -= got;
  }
  return true;
}

std::string Child::readAll() {
  std::string o;
  char b[8192];
  DWORD got = 0;
  while (ReadFile(out_.h, b, sizeof b, &got, nullptr) && got) o.append(b, got);
  return o;
}

bool Child::write(const void* src, size_t n) {
  const char* p = static_cast<const char*>(src);
  while (n) {
    DWORD put = 0;
    if (!WriteFile(in_.h, p, DWORD(std::min<size_t>(n, 1 << 24)), &put, nullptr)) return false;
    p += put;
    n -= put;
  }
  return true;
}

int Child::wait() {
  in_.close();
  WaitForSingleObject(proc_.h, INFINITE);
  if (errThread_.joinable()) errThread_.join();
  DWORD code = 1;
  GetExitCodeProcess(proc_.h, &code);
  return int(code);
}

std::string Child::errorText() {
  std::lock_guard<std::mutex> g(m_);
  std::string o;
  for (const auto& l : tail_) o += (o.empty() ? "" : "；") + l;
  return o;
}

std::string findTool(const std::string& name, const std::optional<std::string>& given) {
  auto isFile = [](const std::wstring& p) {
    const DWORD a = GetFileAttributesW(p.c_str());
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
  };
  // 给的是路径就照用；只给个名字（ffmpeg）就和下面一样去找
  if (given && given->find_first_of("/\\") != std::string::npos) {
    std::string g = *given;
    if (name != "ffmpeg") {  // ffprobe 和 ffmpeg 放在一起
      g = g.substr(0, g.find_last_of("/\\") + 1) + name + ".exe";
    }
    if (isFile(toWide(g))) return g;
    if (name == "ffmpeg") throw UsageError{"--ffmpeg 给的文件不能运行：" + *given};
  }
  wchar_t me[32768];
  const DWORD n = GetModuleFileNameW(nullptr, me, 32768);
  std::wstring dir(me, n);
  dir.resize(dir.find_last_of(L'\\') + 1);
  const std::wstring file = toWide(name) + L".exe";
  if (isFile(dir + file)) return toUtf8(dir + file);
  wchar_t found[32768];
  if (SearchPathW(nullptr, file.c_str(), nullptr, 32768, found, nullptr)) return toUtf8(found);
  throw UsageError{"找不到 " + name + "，用 --ffmpeg 指定"};
}
