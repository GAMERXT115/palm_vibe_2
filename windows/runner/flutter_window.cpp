#include "flutter_window.h"

#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>
#include <string>
#include <vector>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

namespace {
class BrowserDropTarget : public IDropTarget {
 public:
  using UrlCallback = std::function<void(const std::string&)>;
  using FileCallback = std::function<void(const std::vector<std::string>&, double, double, int)>;
  BrowserDropTarget(HWND hwnd, UrlCallback cb, FileCallback fcb) : hwnd_(hwnd), cb_(std::move(cb)), fcb_(std::move(fcb)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppv = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
  ULONG STDMETHODCALLTYPE Release() override {
    ULONG r = --ref_;
    if (r == 0) delete this;
    return r;
  }

  bool HasLocalFiles(IDataObject* data) {
    if (!data) return false;
    FORMATETC fmt_hdrop = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return data->QueryGetData(&fmt_hdrop) == S_OK;
  }

  bool HasBrowserUrl(IDataObject* data) {
    if (!data) return false;
    if (HasLocalFiles(data)) return true;
    FORMATETC fmt_url = {static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"UniformResourceLocatorW")), nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    FORMATETC fmt_html = {static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"HTML Format")), nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return data->QueryGetData(&fmt_url) == S_OK || data->QueryGetData(&fmt_html) == S_OK;
  }

  std::vector<std::string> ExtractFiles(IDataObject* data) {
    std::vector<std::string> paths;
    FORMATETC fmt_hdrop = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (data->GetData(&fmt_hdrop, &stg) == S_OK && stg.hGlobal) {
      HDROP hdrop = static_cast<HDROP>(GlobalLock(stg.hGlobal));
      if (hdrop) {
        UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
        for (UINT i = 0; i < count; ++i) {
          UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
          if (len > 0) {
            std::wstring wpath(len + 1, L'\0');
            DragQueryFileW(hdrop, i, wpath.data(), len + 1);
            int u8len = WideCharToMultiByte(CP_UTF8, 0, wpath.c_str(), -1, nullptr, 0, nullptr, nullptr);
            if (u8len > 0) {
              std::string u8(u8len - 1, '\0');
              WideCharToMultiByte(CP_UTF8, 0, wpath.c_str(), -1, u8.data(), u8len, nullptr, nullptr);
              paths.push_back(std::move(u8));
            }
          }
        }
        GlobalUnlock(stg.hGlobal);
      }
      ReleaseStgMedium(&stg);
    }
    return paths;
  }

  std::string ExtractUrl(IDataObject* data) {
    FORMATETC fmt_html = {static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"HTML Format")), nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (data->GetData(&fmt_html, &stg) == S_OK && stg.hGlobal) {
      const char* raw = static_cast<const char*>(GlobalLock(stg.hGlobal));
      if (raw) {
        std::string html(raw);
        GlobalUnlock(stg.hGlobal);
        auto pos = html.find("<img");
        if (pos != std::string::npos) {
          auto src_pos = html.find("src=\"", pos);
          if (src_pos != std::string::npos) {
            src_pos += 5;
            auto end_pos = html.find('"', src_pos);
            if (end_pos != std::string::npos) {
              ReleaseStgMedium(&stg);
              return html.substr(src_pos, end_pos - src_pos);
            }
          }
        }
      }
      ReleaseStgMedium(&stg);
    }
    FORMATETC fmt_url = {static_cast<CLIPFORMAT>(RegisterClipboardFormatW(L"UniformResourceLocatorW")), nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    if (data->GetData(&fmt_url, &stg) == S_OK && stg.hGlobal) {
      const wchar_t* wraw = static_cast<const wchar_t*>(GlobalLock(stg.hGlobal));
      if (wraw) {
        int len = WideCharToMultiByte(CP_UTF8, 0, wraw, -1, nullptr, 0, nullptr, nullptr);
        std::string out(len > 0 ? len - 1 : 0, '\0');
        if (len > 0) WideCharToMultiByte(CP_UTF8, 0, wraw, -1, out.data(), len, nullptr, nullptr);
        GlobalUnlock(stg.hGlobal);
        ReleaseStgMedium(&stg);
        return out;
      }
      ReleaseStgMedium(&stg);
    }
    return "";
  }

  void NotifyPos(POINTL pt, int phase) {
    if (!has_files_ || !fcb_) return;
    POINT client{pt.x, pt.y};
    ScreenToClient(hwnd_, &client);
    UINT dpi = GetDpiForWindow(hwnd_);
    double scale = dpi > 0 ? (dpi / 96.0) : 1.0;
    fcb_({}, client.x / scale, client.y / scale, phase);
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
    has_files_ = HasLocalFiles(data);
    allow_ = has_files_ || HasBrowserUrl(data);
    *effect = allow_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    NotifyPos(pt, 0);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL pt, DWORD* effect) override {
    *effect = allow_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    NotifyPos(pt, 1);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (has_files_ && fcb_) fcb_({}, 0, 0, 2);
    allow_ = false;
    has_files_ = false;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL pt, DWORD* effect) override {
    if (allow_) {
      if (has_files_) {
        auto files = ExtractFiles(data);
        POINT client{pt.x, pt.y};
        ScreenToClient(hwnd_, &client);
        UINT dpi = GetDpiForWindow(hwnd_);
        double scale = dpi > 0 ? (dpi / 96.0) : 1.0;
        if (!files.empty() && fcb_) fcb_(files, client.x / scale, client.y / scale, 3);
      } else {
        std::string url = ExtractUrl(data);
        if (!url.empty() && cb_) cb_(url);
      }
      *effect = DROPEFFECT_COPY;
    } else {
      *effect = DROPEFFECT_NONE;
    }
    allow_ = false;
    has_files_ = false;
    return S_OK;
  }

 private:
  ULONG ref_ = 1;
  HWND hwnd_ = nullptr;
  bool allow_ = false;
  bool has_files_ = false;
  UrlCallback cb_;
  FileCallback fcb_;
};
}  // namespace


#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  auto browser_ch = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "palmvibe/browser_drop",
      &flutter::StandardMethodCodec::GetInstance());
  auto file_ch = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "palmvibe/native_file_drop",
      &flutter::StandardMethodCodec::GetInstance());
  auto* ch_ptr = browser_ch.release();
  auto* fch_ptr = file_ch.release();
  HWND child_hwnd = flutter_controller_->view()->GetNativeWindow();
  RevokeDragDrop(child_hwnd);
  RegisterDragDrop(child_hwnd, new BrowserDropTarget(
      child_hwnd,
      [ch_ptr](const std::string& url) {
        ch_ptr->InvokeMethod("onUrlDropped", std::make_unique<flutter::EncodableValue>(url));
      },
      [fch_ptr](const std::vector<std::string>& files, double x, double y, int phase) {
        flutter::EncodableList list;
        for (const auto& f : files) list.push_back(flutter::EncodableValue(f));
        flutter::EncodableMap args;
        args[flutter::EncodableValue("files")] = flutter::EncodableValue(list);
        args[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
        args[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
        args[flutter::EncodableValue("phase")] = flutter::EncodableValue(phase);
        fch_ptr->InvokeMethod("onFileDrop", std::make_unique<flutter::EncodableValue>(args));
      }));

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
