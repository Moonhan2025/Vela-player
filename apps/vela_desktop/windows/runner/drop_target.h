#ifndef RUNNER_DROP_TARGET_H_
#define RUNNER_DROP_TARGET_H_

#include <windows.h>
#include <oleidl.h>

class FlutterWindow;

// One STA drop target shared by the Flutter child and its resize frame.
class DropTarget final : public IDropTarget {
 public:
  DropTarget(FlutterWindow* owner, HWND parent, HWND child);
  void Register();
  void Detach();

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override;
  ULONG STDMETHODCALLTYPE AddRef() override;
  ULONG STDMETHODCALLTYPE Release() override;
  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD keys,
                                     POINTL point, DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragOver(DWORD keys, POINTL point,
                                    DWORD* effect) override;
  HRESULT STDMETHODCALLTYPE DragLeave() override;
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD keys, POINTL point,
                                 DWORD* effect) override;

 private:
  ~DropTarget() = default;
  void UpdateHover(POINTL point, DWORD* effect);

  FlutterWindow* owner_;
  const HWND parent_;
  const HWND child_;
  ULONG references_ = 1;
  bool parent_registered_ = false;
  bool child_registered_ = false;
  bool has_files_ = false;
};

#endif  // RUNNER_DROP_TARGET_H_
