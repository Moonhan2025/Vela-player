#include "drop_target.h"

#include <ole2.h>

#include <initializer_list>
#include <memory>

#include "flutter_window.h"
#include "utils.h"

namespace {

FORMATETC FileDropFormat() {
  return {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
}

bool RegisterFileDrop(HWND window, IDropTarget* target) {
  constexpr UINT kCopyGlobalData = 0x0049;
  for (const UINT message : {static_cast<UINT>(WM_DROPFILES),
                             static_cast<UINT>(WM_COPYDATA), kCopyGlobalData}) {
    if (!ChangeWindowMessageFilterEx(window, message, MSGFLT_ALLOW, nullptr)) {
      PlanBLog(L"file drop: message filter hwnd=%p msg=%04x err=%lu",
               window, message, GetLastError());
    }
  }
  DragAcceptFiles(window, TRUE);

  const HRESULT result = RegisterDragDrop(window, target);
  if (FAILED(result)) {
    PlanBLog(L"file drop: OLE registration hwnd=%p hr=%08lx", window,
             static_cast<unsigned long>(result));
  }
  return SUCCEEDED(result);
}

}  // namespace

DropTarget::DropTarget(FlutterWindow* owner, HWND parent, HWND child)
    : owner_(owner), parent_(parent), child_(child) {}

void DropTarget::Register() {
  parent_registered_ = RegisterFileDrop(parent_, this);
  child_registered_ = RegisterFileDrop(child_, this);
}

void DropTarget::Detach() {
  owner_ = nullptr;
  has_files_ = false;
  if (child_registered_) {
    child_registered_ = false;
    RevokeDragDrop(child_);
  }
  if (parent_registered_) {
    parent_registered_ = false;
    RevokeDragDrop(parent_);
  }
  DragAcceptFiles(child_, FALSE);
  DragAcceptFiles(parent_, FALSE);
}

HRESULT STDMETHODCALLTYPE DropTarget::QueryInterface(REFIID iid, void** object) {
  if (object == nullptr) return E_POINTER;
  *object = nullptr;
  if (iid != __uuidof(IUnknown) && iid != __uuidof(IDropTarget)) {
    return E_NOINTERFACE;
  }
  *object = static_cast<IDropTarget*>(this);
  AddRef();
  return S_OK;
}

ULONG STDMETHODCALLTYPE DropTarget::AddRef() {
  return ++references_;
}

ULONG STDMETHODCALLTYPE DropTarget::Release() {
  const ULONG remaining = --references_;
  if (remaining == 0) delete this;
  return remaining;
}

HRESULT STDMETHODCALLTYPE DropTarget::DragEnter(IDataObject* data, DWORD,
                                                POINTL point, DWORD* effect) {
  if (effect == nullptr) return E_POINTER;
  auto format = FileDropFormat();
  has_files_ = owner_ != nullptr && data != nullptr &&
               data->QueryGetData(&format) == S_OK;
  UpdateHover(point, effect);
  return S_OK;
}

HRESULT STDMETHODCALLTYPE DropTarget::DragOver(DWORD, POINTL point,
                                               DWORD* effect) {
  if (effect == nullptr) return E_POINTER;
  UpdateHover(point, effect);
  return S_OK;
}

void DropTarget::UpdateHover(POINTL point, DWORD* effect) {
  const bool can_copy = has_files_ && (*effect & DROPEFFECT_COPY) != 0;
  *effect = DROPEFFECT_NONE;
  if (owner_ == nullptr) return;
  POINT client_point{point.x, point.y};
  if (!can_copy || !ScreenToClient(child_, &client_point)) {
    owner_->EmitFileDragState(false);
    return;
  }
  const UINT dpi = FlutterDesktopGetDpiForHWND(child_);
  const double scale = dpi > 0 ? dpi / 96.0 : 1.0;
  owner_->EmitFileDragState(true, client_point.x / scale, client_point.y / scale);
  *effect = DROPEFFECT_COPY;
}

HRESULT STDMETHODCALLTYPE DropTarget::DragLeave() {
  has_files_ = false;
  if (owner_ != nullptr) owner_->ScheduleFileDragLeave();
  return S_OK;
}

HRESULT STDMETHODCALLTYPE DropTarget::Drop(IDataObject* data, DWORD, POINTL,
                                           DWORD* effect) {
  if (owner_ != nullptr) owner_->EmitFileDragState(false);
  const bool had_files = has_files_;
  has_files_ = false;
  if (effect == nullptr) return E_POINTER;
  const bool can_copy = (*effect & DROPEFFECT_COPY) != 0;
  *effect = DROPEFFECT_NONE;
  if (owner_ == nullptr || data == nullptr || !had_files || !can_copy) {
    return S_OK;
  }

  auto format = FileDropFormat();
  STGMEDIUM medium{};
  if (FAILED(data->GetData(&format, &medium))) return S_OK;
  const std::unique_ptr<STGMEDIUM, decltype(&ReleaseStgMedium)> release(
      &medium, ReleaseStgMedium);
  // GetData can pump messages and detach the target before returning.
  if (owner_ != nullptr && medium.tymed == TYMED_HGLOBAL &&
      owner_->HandleDropFiles(reinterpret_cast<HDROP>(medium.hGlobal),
                                /*finish_drop=*/false)) {
    *effect = DROPEFFECT_COPY;
  }
  return S_OK;
}
