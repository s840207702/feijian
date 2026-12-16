#include "update_apply.h"

#include <windows.h>

#include <shellapi.h>
#include <tlhelp32.h>

#include <string>
#include <vector>

namespace {

using std::wstring;

bool Exists(const wstring& path) {
  return ::GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES;
}

// 杀毒软件、资源管理器常常会把刚动过的文件占住一小会儿：等等再试，最多十秒。
bool Move(const wstring& from, const wstring& to) {
  for (int i = 0; i < 40; i++) {
    if (::MoveFileExW(from.c_str(), to.c_str(), 0)) return true;
    const DWORD e = ::GetLastError();
    if (e != ERROR_ACCESS_DENIED && e != ERROR_SHARING_VIOLATION && e != ERROR_LOCK_VIOLATION) return false;
    ::Sleep(250);
  }
  return false;
}

std::vector<wstring> List(const wstring& dir) {
  std::vector<wstring> names;
  WIN32_FIND_DATAW d;
  HANDLE h = ::FindFirstFileW((dir + L"\\*").c_str(), &d);
  if (h == INVALID_HANDLE_VALUE) return names;
  do {
    const wstring n = d.cFileName;
    if (n != L"." && n != L"..") names.push_back(n);
  } while (::FindNextFileW(h, &d));
  ::FindClose(h);
  return names;
}

bool StartsWith(const wstring& path, const wstring& head) {
  return path.size() > head.size() &&
         ::CompareStringOrdinal(path.c_str(), static_cast<int>(head.size()), head.c_str(),
                                static_cast<int>(head.size()), TRUE) == CSTR_EQUAL;
}

// 整个删掉；快捷方式一类的链接只删它自己，不进去。
void Remove(const wstring& path) {
  const DWORD a = ::GetFileAttributesW(path.c_str());
  if (a == INVALID_FILE_ATTRIBUTES) return;
  if (a & FILE_ATTRIBUTE_READONLY) ::SetFileAttributesW(path.c_str(), a & ~FILE_ATTRIBUTE_READONLY);
  if (!(a & FILE_ATTRIBUTE_DIRECTORY)) {
    ::DeleteFileW(path.c_str());
    return;
  }
  if (!(a & FILE_ATTRIBUTE_REPARSE_POINT)) {
    for (const auto& n : List(path)) Remove(path + L"\\" + n);
  }
  ::RemoveDirectoryW(path.c_str());
}

// [dir] 里的程序还有没有在跑（另外开着的窗口、没收尾的 ffmpeg）。
bool InUse(const wstring& dir) {
  bool used = false;
  HANDLE snap = ::CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE) return false;
  PROCESSENTRY32W e = {sizeof(e)};
  for (BOOL ok = ::Process32FirstW(snap, &e); ok && !used; ok = ::Process32NextW(snap, &e)) {
    if (e.th32ProcessID == ::GetCurrentProcessId()) continue;
    HANDLE p = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, e.th32ProcessID);
    if (!p) continue;
    wchar_t path[32768];
    DWORD n = 32768;
    if (::QueryFullProcessImageNameW(p, 0, path, &n)) {
      used = StartsWith(wstring(path, n), dir + L"\\");
    }
    ::CloseHandle(p);
  }
  ::CloseHandle(snap);
  return used;
}

void Open(const wstring& dir) {
  const wstring exe = dir + L"\\feijian.exe";
  ::ShellExecuteW(nullptr, L"open", exe.c_str(), nullptr, dir.c_str(), SW_SHOWNORMAL);
}

void NoteFailure(const wstring& stage, const wstring& name) {
  HANDLE f = ::CreateFileW((stage + L"\\failed.txt").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL, nullptr);
  if (f == INVALID_HANDLE_VALUE) return;
  DWORD n;
  ::WriteFile(f, name.c_str(), static_cast<DWORD>(name.size() * sizeof(wchar_t)), &n, nullptr);
  ::CloseHandle(f);
}

// 把 [root]（新版）里的每一样换进 [app]，旧的先挪到 [old]。有一样不成就全部退回去。
bool Swap(const wstring& root, const wstring& app, const wstring& old, wstring* failed) {
  struct Step {
    wstring name;
    bool had, placed;
  };
  std::vector<Step> steps;
  for (const auto& n : List(root)) {
    Step s = {n, Exists(app + L"\\" + n), false};
    const bool away = !s.had || Move(app + L"\\" + n, old + L"\\" + n);
    s.placed = away && Move(root + L"\\" + n, app + L"\\" + n);
    if (away) steps.push_back(s);
    if (s.placed) continue;
    *failed = n;
    for (auto it = steps.rbegin(); it != steps.rend(); ++it) {
      if (it->placed) Move(app + L"\\" + it->name, root + L"\\" + it->name);
      if (it->had) Move(old + L"\\" + it->name, app + L"\\" + it->name);
    }
    return false;
  }
  return true;
}

void Apply(DWORD pid, const wstring& app, const wstring& stage, bool reopen) {
  if (HANDLE p = ::OpenProcess(SYNCHRONIZE, FALSE, pid)) {
    const DWORD r = ::WaitForSingleObject(p, 30000);
    ::CloseHandle(p);
    if (r != WAIT_OBJECT_0) return;
  }
  // 自己（新版的 feijian.exe）也在 app 下面的 .feijian-update 里，InUse 不算自己。
  for (int i = 0; InUse(app); i++) {
    if (i == 20) {  // 还开着另一个窗口：这次不换，下次退出再来
      if (reopen) Open(app);
      return;
    }
    ::Sleep(250);
  }
  wchar_t self[32768];
  const DWORD n = ::GetModuleFileNameW(nullptr, self, 32768);
  if (n == 0 || n == 32768) return;
  wstring root(self, n);
  root.resize(root.find_last_of(L'\\'));
  // 只认这几个位置的关系：新版在放新版的文件夹里，软件文件夹里真有非剪。
  if (!StartsWith(root, stage + L"\\")) return;
  if (!Exists(app + L"\\feijian.exe") || !Exists(app + L"\\data\\app.so")) return;

  const wstring old = stage + L"\\old";
  Remove(old);
  wstring failed;
  if (!::CreateDirectoryW(old.c_str(), nullptr)) {
    NoteFailure(stage, L"old");
  } else if (!Swap(root, app, old, &failed)) {
    NoteFailure(stage, failed);
  } else {
    Remove(stage);  // 剩下删不掉的，新版启动时再清
  }
  if (reopen) Open(app);
}

}  // namespace

bool RunUpdateApply() {
  int argc = 0;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (!argv) return false;
  const bool mine = argc == 6 && wstring(argv[1]) == L"--feijian-apply-update";
  if (mine) Apply(wcstoul(argv[2], nullptr, 10), argv[3], argv[4], wstring(argv[5]) == L"1");
  ::LocalFree(argv);
  return mine;
}
