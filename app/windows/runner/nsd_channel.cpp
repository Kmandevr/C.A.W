// The `caw/nsd` method channel on Windows (see nsd_channel.h). It only reports what the network says: the Dart
// side (lib/platform/nsd.dart) parses every record as untrusted and applies the limits on what is listed. This side
// bounds its own work (one resolve at a time, at most 32 names waiting, 64 known, 16 TXT entries, a 256-event queue).
// DNS-SD calls (windns.h, Windows 10) come from dnsapi.dll, delay-loaded and probed before first use.
#include "nsd_channel.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windns.h>
#include <windows.h>

#include <atomic>
#include <cstdint>
#include <cwchar>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#ifndef UNICODE
#error "nsd_channel.cpp expects the wide DNS record types (UNICODE)"
#endif

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using MethodResultPtr = std::unique_ptr<flutter::MethodResult<EncodableValue>>;

constexpr UINT kWake = WM_APP + 0x31;
constexpr UINT_PTR kTimerId = 0x4e5344;
constexpr UINT kTimerMs = 2000;
constexpr ULONGLONG kResolveTimeoutMs = 10000;
constexpr size_t kMaxPending = 32;
constexpr size_t kMaxKnown = 64;
constexpr size_t kMaxTxt = 16;
constexpr size_t kMaxText = 255;
constexpr size_t kMaxEvents = 256;
constexpr size_t kMaxNameChars = 255;
constexpr wchar_t kBrowseName[] = L"_caw._tcp.local";
constexpr wchar_t kSuffix[] = L"._caw._tcp.local";
constexpr char kServiceType[] = "_caw._tcp";

std::wstring Utf16(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  const int n = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                                      static_cast<int>(utf8.size()), nullptr, 0);
  if (n <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(n), L'\0');
  ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(), static_cast<int>(utf8.size()), &out[0], n);
  return out;
}

std::string Utf8(const wchar_t* wide) {
  if (wide == nullptr || wide[0] == L'\0') return std::string();
  const int n = ::WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
  if (n <= 1) return std::string();
  std::string out(static_cast<size_t>(n), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide, -1, &out[0], n, nullptr, nullptr);
  out.resize(static_cast<size_t>(n) - 1);
  return out;
}

const EncodableValue* Arg(const EncodableMap* args, const char* name) {
  if (args == nullptr) return nullptr;
  const auto it = args->find(EncodableValue(name));
  return it == args->end() ? nullptr : &it->second;
}

int IntArg(const EncodableMap* args, const char* name, int fallback) {
  const auto* v = Arg(args, name);
  if (v == nullptr) return fallback;
  if (const auto* i = std::get_if<int32_t>(v)) return *i;
  if (const auto* l = std::get_if<int64_t>(v)) return static_cast<int>(*l);
  return fallback;
}

std::string StringArg(const EncodableMap* args, const char* name) {
  const auto* v = Arg(args, name);
  const auto* s = v == nullptr ? nullptr : std::get_if<std::string>(v);
  return s == nullptr ? std::string() : *s;
}

// The instance name inside a full "<instance>._caw._tcp.local" name; empty when it is not one of ours.
std::wstring InstanceOf(const wchar_t* full) {
  if (full == nullptr) return std::wstring();
  const std::wstring name(full);
  const size_t suffix = wcslen(kSuffix);
  if (name.size() <= suffix || name.size() > kMaxNameChars) return std::wstring();
  if (::_wcsicmp(name.c_str() + name.size() - suffix, kSuffix) != 0) return std::wstring();
  return name.substr(0, name.size() - suffix);
}

enum class EventKind { Found, Lost, Resolved, ResolveFailed };

// What a system thread hands to the platform thread.
struct Event {
  EventKind kind = EventKind::Found;
  uint64_t browse = 0;   // the browse it belongs to
  uint64_t resolve = 0;  // the resolve, for Resolved and ResolveFailed
  std::wstring instance;
  std::string host;
  int port = 0;
  std::vector<std::pair<std::string, std::string>> txt;
};

struct Browse {
  DNS_SERVICE_CANCEL cancel{};
  DNS_SERVICE_BROWSE_REQUEST request{};
};

struct Resolve {
  DNS_SERVICE_CANCEL cancel{};
  DNS_SERVICE_RESOLVE_REQUEST request{};
  std::wstring query;  // the request's QueryName is a mutable PWSTR
  std::wstring instance;
  uint64_t browse = 0;
  ULONGLONG started = 0;
};

struct Registration {
  DNS_SERVICE_REGISTER_REQUEST request{};
  PDNS_SERVICE_INSTANCE instance = nullptr;
  bool ending = false;
};

struct State {
  // The system threads and the platform thread share these under |mutex|.
  std::mutex mutex;
  std::map<uint64_t, std::shared_ptr<Browse>> browses;
  std::map<uint64_t, std::shared_ptr<Resolve>> resolves;
  std::map<uint64_t, std::shared_ptr<Registration>> registrations;
  std::deque<Event> events;
  uint64_t next_id = 1;
  std::atomic<HWND> window{nullptr};

  // Platform thread only.
  std::unique_ptr<flutter::MethodChannel<EncodableValue>> channel;
  uint64_t active_browse = 0;
  uint64_t active_registration = 0;
  uint64_t active_resolve = 0;
  std::set<std::wstring> known;         // instances listed or being resolved
  std::deque<std::wstring> pending;     // instances waiting to be resolved
};

// Never destroyed: a callback may still arrive while the process shuts down.
State& S() {
  static State* state = new State();
  return *state;
}

// The DNS-SD entry points exist from Windows 10; probe so an older system just reports "unsupported".
bool Available() {
  static const bool ok = [] {
    HMODULE dll = ::LoadLibraryExW(L"dnsapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (dll == nullptr) return false;
    const char* names[] = {"DnsServiceBrowse",         "DnsServiceBrowseCancel",     "DnsServiceResolve",
                           "DnsServiceResolveCancel",  "DnsServiceRegister",         "DnsServiceDeRegister",
                           "DnsServiceConstructInstance", "DnsServiceFreeInstance"};
    for (const char* name : names) {
      if (::GetProcAddress(dll, name) == nullptr) return false;
    }
    return true;
  }();
  return ok;
}

void Wake() {
  HWND window = S().window.load();
  if (window != nullptr) ::PostMessageW(window, kWake, 0, 0);
}

void Push(Event event) {
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    if (S().events.size() >= kMaxEvents) return;
    S().events.push_back(std::move(event));
  }
  Wake();
}

// The calls return DNS_REQUEST_PENDING (a signed constant) when the request was accepted.
bool Pending(DWORD status) { return status == static_cast<DWORD>(DNS_REQUEST_PENDING); }

uint64_t IdOf(PVOID context) { return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(context)); }
PVOID ContextOf(uint64_t id) { return reinterpret_cast<PVOID>(static_cast<uintptr_t>(id)); }

// ---- System-thread callbacks: copy what is needed, hand it over, free what the system gave. ----

VOID WINAPI OnBrowse(DWORD status, PVOID context, PDNS_RECORD records) {
  const uint64_t id = IdOf(context);
  if (status == ERROR_CANCELLED) {
    std::lock_guard<std::mutex> lock(S().mutex);
    S().browses.erase(id);
  } else if (status == ERROR_SUCCESS) {
    for (PDNS_RECORD r = records; r != nullptr; r = r->pNext) {
      if (r->wType != DNS_TYPE_PTR) continue;
      std::wstring instance = InstanceOf(r->Data.PTR.pNameHost);
      if (instance.empty()) continue;
      Event e;
      // A record with a TTL of zero is a goodbye.
      e.kind = r->dwTtl == 0 ? EventKind::Lost : EventKind::Found;
      e.browse = id;
      e.instance = std::move(instance);
      Push(std::move(e));
    }
  }
  if (records != nullptr) DnsRecordListFree(records, DnsFreeRecordList);
}

VOID WINAPI OnResolve(DWORD status, PVOID context, PDNS_SERVICE_INSTANCE instance) {
  const uint64_t id = IdOf(context);
  std::shared_ptr<Resolve> resolve;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    const auto it = S().resolves.find(id);
    if (it != S().resolves.end()) {
      resolve = it->second;
      S().resolves.erase(it);
    }
  }
  if (resolve) {
    Event e;
    e.kind = EventKind::ResolveFailed;
    e.browse = resolve->browse;
    e.resolve = id;
    e.instance = resolve->instance;
    if (status == ERROR_SUCCESS && instance != nullptr && instance->ip4Address != nullptr) {
      // IP4_ADDRESS is in network byte order: its bytes in memory are the dotted quad.
      const BYTE* b = reinterpret_cast<const BYTE*>(instance->ip4Address);
      e.host = std::to_string(b[0]) + "." + std::to_string(b[1]) + "." + std::to_string(b[2]) + "." +
               std::to_string(b[3]);
      e.port = instance->wPort;
      const DWORD count = instance->dwPropertyCount < kMaxTxt ? instance->dwPropertyCount : kMaxTxt;
      for (DWORD i = 0; i < count; ++i) {
        const wchar_t* key = instance->keys != nullptr ? instance->keys[i] : nullptr;
        const wchar_t* value = instance->values != nullptr ? instance->values[i] : nullptr;
        if (key == nullptr || wcslen(key) > kMaxText) continue;
        if (value != nullptr && wcslen(value) > kMaxText) continue;
        e.txt.emplace_back(Utf8(key), Utf8(value));
      }
      e.kind = EventKind::Resolved;
    }
    Push(std::move(e));
  }
  if (instance != nullptr) DnsServiceFreeInstance(instance);
}

VOID WINAPI OnRegister(DWORD status, PVOID context, PDNS_SERVICE_INSTANCE /*copy*/) {
  const uint64_t id = IdOf(context);
  std::shared_ptr<Registration> reg;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    const auto it = S().registrations.find(id);
    if (it == S().registrations.end()) return;
    // Done once withdrawn, or once a registration has failed (nothing is advertised then).
    if (!it->second->ending && status == ERROR_SUCCESS) return;
    reg = it->second;
    S().registrations.erase(it);
  }
  // The instance this app built is freed here; the copy the system passes is left alone (it may be shared).
  if (reg->instance != nullptr) DnsServiceFreeInstance(reg->instance);
}

// ---- Platform thread. ----

void Invoke(const char* method, EncodableValue arguments) {
  if (S().channel) S().channel->InvokeMethod(method, std::make_unique<EncodableValue>(std::move(arguments)));
}

void StopResolves() {
  std::vector<std::shared_ptr<Resolve>> all;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    for (auto& e : S().resolves) all.push_back(e.second);
  }
  // Each cancel ends in one callback (ERROR_CANCELLED) that removes the entry.
  for (auto& r : all) DnsServiceResolveCancel(&r->cancel);
  S().active_resolve = 0;
}

void StopBrowse() {
  const uint64_t id = S().active_browse;
  S().active_browse = 0;
  S().known.clear();
  S().pending.clear();
  HWND window = S().window.load();
  if (window != nullptr) ::KillTimer(window, kTimerId);
  StopResolves();
  if (id == 0) return;
  std::shared_ptr<Browse> browse;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    const auto it = S().browses.find(id);
    if (it != S().browses.end()) browse = it->second;
  }
  // The callback that follows a cancel removes the entry; events of this browse are ignored from now on.
  if (browse) DnsServiceBrowseCancel(&browse->cancel);
}

bool StartBrowse() {
  StopBrowse();
  auto browse = std::make_shared<Browse>();
  uint64_t id;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    id = S().next_id++;
    S().browses[id] = browse;
  }
  browse->request.Version = DNS_QUERY_REQUEST_VERSION1;
  browse->request.InterfaceIndex = 0;
  browse->request.QueryName = kBrowseName;
  browse->request.pBrowseCallback = OnBrowse;
  browse->request.pQueryContext = ContextOf(id);
  if (!Pending(static_cast<DWORD>(DnsServiceBrowse(&browse->request, &browse->cancel)))) {
    std::lock_guard<std::mutex> lock(S().mutex);
    S().browses.erase(id);
    return false;
  }
  S().active_browse = id;
  HWND window = S().window.load();
  if (window != nullptr) ::SetTimer(window, kTimerId, kTimerMs, nullptr);
  return true;
}

// Resolves the next waiting name, one at a time.
void Pump() {
  while (S().active_browse != 0 && S().active_resolve == 0 && !S().pending.empty()) {
    const std::wstring instance = S().pending.front();
    S().pending.pop_front();
    auto resolve = std::make_shared<Resolve>();
    resolve->instance = instance;
    resolve->query = instance + kSuffix;
    resolve->browse = S().active_browse;
    resolve->started = ::GetTickCount64();
    uint64_t id;
    {
      std::lock_guard<std::mutex> lock(S().mutex);
      id = S().next_id++;
      S().resolves[id] = resolve;
    }
    resolve->request.Version = DNS_QUERY_REQUEST_VERSION1;
    resolve->request.InterfaceIndex = 0;
    resolve->request.QueryName = &resolve->query[0];
    resolve->request.pResolveCompletionCallback = OnResolve;
    resolve->request.pQueryContext = ContextOf(id);
    if (Pending(static_cast<DWORD>(DnsServiceResolve(&resolve->request, &resolve->cancel)))) {
      S().active_resolve = id;
    } else {
      {
        std::lock_guard<std::mutex> lock(S().mutex);
        S().resolves.erase(id);
      }
      S().known.erase(instance);
    }
  }
}

void HandleEvent(Event& e) {
  if (e.kind == EventKind::Resolved || e.kind == EventKind::ResolveFailed) {
    if (e.resolve == S().active_resolve) S().active_resolve = 0;
    if (e.browse != S().active_browse) return;
    if (e.kind == EventKind::Resolved && e.port >= 1 && e.port <= 65535) {
      EncodableMap txt;
      for (const auto& kv : e.txt) txt[EncodableValue(kv.first)] = EncodableValue(kv.second);
      EncodableMap record;
      record[EncodableValue("name")] = EncodableValue(Utf8(e.instance.c_str()));
      record[EncodableValue("host")] = EncodableValue(e.host);
      record[EncodableValue("port")] = EncodableValue(e.port);
      record[EncodableValue("txt")] = EncodableValue(txt);
      Invoke("found", EncodableValue(record));
    } else {
      // Not listed: a later announcement may be tried again.
      S().known.erase(e.instance);
    }
    return;
  }
  if (e.browse != S().active_browse) return;
  if (e.kind == EventKind::Found) {
    if (S().known.count(e.instance) != 0 || S().known.size() >= kMaxKnown || S().pending.size() >= kMaxPending) {
      return;
    }
    S().known.insert(e.instance);
    S().pending.push_back(e.instance);
  } else {
    S().known.erase(e.instance);
    for (auto it = S().pending.begin(); it != S().pending.end(); ++it) {
      if (*it == e.instance) {
        S().pending.erase(it);
        break;
      }
    }
    EncodableMap lost;
    lost[EncodableValue("name")] = EncodableValue(Utf8(e.instance.c_str()));
    Invoke("lost", EncodableValue(lost));
  }
}

void Drain() {
  std::deque<Event> events;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    events.swap(S().events);
  }
  for (Event& e : events) HandleEvent(e);
  Pump();
}

// A resolve that has not answered in time is cancelled; its callback then frees the way for the next.
void OnTimer() {
  if (S().active_resolve == 0) return;
  std::shared_ptr<Resolve> resolve;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    const auto it = S().resolves.find(S().active_resolve);
    if (it != S().resolves.end()) resolve = it->second;
  }
  if (resolve && ::GetTickCount64() - resolve->started > kResolveTimeoutMs) {
    DnsServiceResolveCancel(&resolve->cancel);
  }
}

void Unadvertise() {
  const uint64_t id = S().active_registration;
  S().active_registration = 0;
  if (id == 0) return;
  std::shared_ptr<Registration> reg;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    const auto it = S().registrations.find(id);
    if (it == S().registrations.end()) return;
    reg = it->second;
    reg->ending = true;
  }
  // The completion callback removes the entry; if the call is refused, no callback will come.
  if (!Pending(static_cast<DWORD>(DnsServiceDeRegister(&reg->request, nullptr)))) {
    {
      std::lock_guard<std::mutex> lock(S().mutex);
      S().registrations.erase(id);
    }
    if (reg->instance != nullptr) DnsServiceFreeInstance(reg->instance);
  }
}

bool Advertise(const EncodableMap* args) {
  Unadvertise();
  if (StringArg(args, "type") != kServiceType) return false;
  const std::wstring name = Utf16(StringArg(args, "name"));
  const int port = IntArg(args, "port", 0);
  if (name.empty() || name.size() > 63 || port < 1 || port > 65535) return false;

  std::vector<std::wstring> keys, values;
  if (const auto* v = Arg(args, "txt")) {
    if (const auto* txt = std::get_if<EncodableMap>(v)) {
      if (txt->size() > kMaxTxt) return false;
      for (const auto& kv : *txt) {
        const auto* k = std::get_if<std::string>(&kv.first);
        const auto* val = std::get_if<std::string>(&kv.second);
        if (k == nullptr || val == nullptr || k->empty() || k->size() > 9 || val->size() > kMaxText) return false;
        keys.push_back(Utf16(*k));
        values.push_back(Utf16(*val));
      }
    }
  }
  std::vector<PCWSTR> key_ptrs, value_ptrs;
  for (size_t i = 0; i < keys.size(); ++i) {
    key_ptrs.push_back(keys[i].c_str());
    value_ptrs.push_back(values[i].c_str());
  }

  // The host name is this PC's, as ".local" names.
  wchar_t computer[256] = {};
  DWORD size = static_cast<DWORD>(sizeof(computer) / sizeof(computer[0]));
  if (!::GetComputerNameExW(ComputerNameDnsHostname, computer, &size) || computer[0] == L'\0') return false;
  const std::wstring host = std::wstring(computer) + L".local";
  const std::wstring service = name + kSuffix;

  PDNS_SERVICE_INSTANCE instance = DnsServiceConstructInstance(
      service.c_str(), host.c_str(), nullptr, nullptr, static_cast<WORD>(port), 0, 0,
      static_cast<DWORD>(key_ptrs.size()), key_ptrs.empty() ? nullptr : key_ptrs.data(),
      value_ptrs.empty() ? nullptr : value_ptrs.data());
  if (instance == nullptr) return false;

  auto reg = std::make_shared<Registration>();
  reg->instance = instance;
  uint64_t id;
  {
    std::lock_guard<std::mutex> lock(S().mutex);
    id = S().next_id++;
    S().registrations[id] = reg;
  }
  reg->request.Version = DNS_QUERY_REQUEST_VERSION1;
  reg->request.InterfaceIndex = 0;
  reg->request.pServiceInstance = instance;
  reg->request.pRegisterCompletionCallback = OnRegister;
  reg->request.pQueryContext = ContextOf(id);
  reg->request.hCredentials = nullptr;
  reg->request.unicastEnabled = FALSE;
  if (!Pending(static_cast<DWORD>(DnsServiceRegister(&reg->request, nullptr)))) {
    {
      std::lock_guard<std::mutex> lock(S().mutex);
      S().registrations.erase(id);
    }
    DnsServiceFreeInstance(instance);
    return false;
  }
  S().active_registration = id;
  return true;
}

void OnCall(const flutter::MethodCall<EncodableValue>& call, MethodResultPtr result) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  const std::string& method = call.method_name();
  if (method == "lanAddress") {
    // Desktop hosting binds every IPv4 interface (lanOnly still limits who is taken), so none is named.
    result->Success(EncodableValue());
  } else if (method == "register") {
    result->Success(EncodableValue(Available() && Advertise(args)));
  } else if (method == "unregister") {
    if (Available()) Unadvertise();
    result->Success();
  } else if (method == "startDiscovery") {
    result->Success(EncodableValue(Available() && StringArg(args, "type") == kServiceType && StartBrowse()));
  } else if (method == "stopDiscovery") {
    if (Available()) StopBrowse();
    result->Success();
  } else {
    result->NotImplemented();
  }
}

}  // namespace

void RegisterNsdChannel(flutter::BinaryMessenger* messenger, HWND window) {
  S().window.store(window);
  S().channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "caw/nsd", &flutter::StandardMethodCodec::GetInstance());
  S().channel->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call, MethodResultPtr result) {
        OnCall(call, std::move(result));
      });
}

void UnregisterNsdChannel() {
  if (Available()) {
    StopBrowse();
    Unadvertise();
  }
  S().window.store(nullptr);
  S().channel = nullptr;
}

bool HandleNsdMessage(UINT message, WPARAM wparam) {
  if (message == kWake) {
    Drain();
    return true;
  }
  if (message == WM_TIMER && wparam == kTimerId) {
    OnTimer();
    return true;
  }
  return false;
}
