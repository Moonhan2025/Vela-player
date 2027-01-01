// Unicode NSIS presentation only. Installation, updates and launch stay in MUI.
#define NOMINMAX
#include <windows.h>
#include <commctrl.h>
#include <algorithm>
#include <array>
#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <vector>
#include <shobjidl.h>
#include <cmath>
#include <string>
#pragma comment(lib, "d2d1")
#pragma comment(lib, "dwrite")
#pragma comment(lib, "windowscodecs")
#pragma comment(lib, "comctl32")

namespace {
using Microsoft::WRL::ComPtr;
using std::wstring;
using Box = D2D1_RECT_F;
using Pt = D2D1_POINT_2F;

constexpr float width = 760, height = 490;
constexpr UINT_PTR timer = 1;
constexpr UINT recoverNative = WM_APP+1;
// Windows may round WM_TIMER up; EndDraw also synchronizes to the display.
constexpr UINT activePeriod = USER_TIMER_MINIMUM;
enum class Page { welcome, progress, finish };
enum Button { install = 101, customize, license, browse, associate, minimize, closeView, later };
constexpr wchar_t className[] = L"Vela.Setup.View";
constexpr wchar_t clippedControl[] = L"Vela.Setup.ClippedControl";
// GWL_STYLE is a 32-bit bitfield even when HWND is pointer-sized.
constexpr DWORD removedStyle = WS_CAPTION | WS_THICKFRAME;
constexpr DWORD addedStyle = WS_POPUP | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
// Modern UI 2/Interface.nsh: navigation, header, branding and separators.
// Leave the page placement rectangle (1018) at its original coordinates.
constexpr std::array chrome = {IDOK, IDCANCEL, 3, 1037, 1038, 1034, 1039, 1028, 1256, 1035, 1045};
// Modern UI 2/Pages/InstallFiles.nsh: list, status, progress, show details.
constexpr std::array instFiles = {1016, 1006, 1004, 1027};

struct View {
  HWND window{}, parent{}, progress{}, progressPage{}, run{}, finishPage{};
  std::array<POINT,chrome.size()> positions{};
  std::array<POINT,instFiles.size()> progressPositions{};
  RECT previous{};
  DWORD style{};
  HWND tip{};
  bool com{}, expanded{}, locked{}, associated{}, animate{}, software{}, failed{};
  Page page = Page::welcome;
  float scale = 1, percent = 0, measured = 0;
  ULONGLONG start{}, transition{}, last{}, pressUntil{};
  wstring directory, version, licenseFile, assets;
  ComPtr<ID2D1Factory> factory;
  ComPtr<IWICImagingFactory> wic;
  ComPtr<IDWriteFactory> write;
  ComPtr<ID2D1RenderTarget> rt;
  ComPtr<ID2D1Bitmap> lake, logo, frost;
  ComPtr<ID2D1SolidColorBrush> brush;
  ComPtr<ID2D1LinearGradientBrush> spectrum, sheen;
  ComPtr<ID2D1Layer> layer;
  struct Format {
    float size;
    bool medium;
    ComPtr<IDWriteTextFormat> font;
  };
  std::vector<Format> formats;
  const wchar_t* family = L"Segoe UI";
  int hovered{}, pressed{}, focus{};
  std::array<float,later+1> hover{};
  float down{}, expansion{}, toggle{}, age{}, elapsed{};
  UINT period{};
};
View view;

Box area(int id) {
  switch (id) {
    case install: return {275,337,485,383};
    case customize: return {274,422,382,460};
    case license: return {392,422,483,460};
    case browse: return {555,202,595,242};
    case associate: return {165,251,595,296};
    case minimize: return {682,10,714,42};
    case closeView: return {714,10,746,42};
    case later: return {320,394,440,434};
    default: return {};
  }
}

int pixels(float units) { return static_cast<int>(std::round(units*view.scale)); }

bool image(const wchar_t* name, ComPtr<ID2D1Bitmap>& bitmap, bool blur = false) {
  ComPtr<IWICBitmapDecoder> decoder;
  ComPtr<IWICBitmapFrameDecode> frame;
  ComPtr<IWICFormatConverter> converter;
  auto& v=view;
  if (FAILED(v.wic->CreateDecoderFromFilename((v.assets+name).c_str(),nullptr,GENERIC_READ,
       WICDecodeMetadataCacheOnLoad,&decoder)) ||
      FAILED(decoder->GetFrame(0,&frame)) ||
      FAILED(v.wic->CreateFormatConverter(&converter)) ||
      FAILED(converter->Initialize(frame.Get(),GUID_WICPixelFormat32bppPBGRA,
             WICBitmapDitherTypeNone,nullptr,0,WICBitmapPaletteTypeCustom))) return false;
  // Two-pass low pass: WIC averages 16 DIP tiles once, D2D interpolates
  // the cached samples only within the rounded glass masks.
  ComPtr<IWICBitmapScaler> scaler;
  IWICBitmapSource* source=converter.Get();
  if (blur) {
    if (FAILED(v.wic->CreateBitmapScaler(&scaler)) ||
        FAILED(scaler->Initialize(source,48,31,WICBitmapInterpolationModeFant))) return false;
    source=scaler.Get();
  }
  return SUCCEEDED(v.rt->CreateBitmapFromWicBitmap(source,&bitmap));
}

bool initDevice() {
  auto& v=view;
  v.brush.Reset(); v.spectrum.Reset(); v.sheen.Reset(); v.layer.Reset();
  v.logo.Reset(); v.lake.Reset(); v.frost.Reset(); v.rt.Reset();
  ComPtr<ID2D1HwndRenderTarget> target;
  auto props=D2D1::RenderTargetProperties(v.software ? D2D1_RENDER_TARGET_TYPE_SOFTWARE :
                                                     D2D1_RENDER_TARGET_TYPE_DEFAULT);
  const auto size=D2D1::SizeU(pixels(width),pixels(height));
  if (FAILED(v.factory->CreateHwndRenderTarget(props,D2D1::HwndRenderTargetProperties(
      v.window,size),&target))) return false;
  v.rt=target;
  v.rt->SetDpi(96,96);
  v.rt->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
  ComPtr<ID2D1GradientStopCollection> stops;
  D2D1_GRADIENT_STOP colors[]={{0,D2D1::ColorF(0x77f4ff)},{.51f,D2D1::ColorF(0xa3baff)},
                               {1,D2D1::ColorF(0xffb8d9)}};
  D2D1_GRADIENT_STOP light[]={{0,D2D1::ColorF(0xf6fcff,.55f)},
    {.033f,D2D1::ColorF(0x99caff,.19f)}, {.55f,D2D1::ColorF(0x64a4ff,.025f)},
    {.91f,D2D1::ColorF(0xf8b2de,.065f)}, {1,D2D1::ColorF(0xffbad4,.30f)}};
  ComPtr<ID2D1GradientStopCollection> highlights;
  return image(L"\\vela-lake.jpg",v.lake) && image(L"\\vela-logo.png",v.logo) &&
         image(L"\\vela-lake.jpg",v.frost,true) &&
         SUCCEEDED(v.rt->CreateLayer(&v.layer)) &&
         SUCCEEDED(v.rt->CreateSolidColorBrush(D2D1::ColorF(0xffffff),&v.brush)) &&
         SUCCEEDED(v.rt->CreateGradientStopCollection(light,5,&highlights)) &&
         SUCCEEDED(v.rt->CreateLinearGradientBrush(D2D1::LinearGradientBrushProperties(
                   {0,337},{0,383}),highlights.Get(),&v.sheen)) &&
         SUCCEEDED(v.rt->CreateGradientStopCollection(colors,3,&stops)) &&
         SUCCEEDED(v.rt->CreateLinearGradientBrush(D2D1::LinearGradientBrushProperties(
                   {228,0},{532,0}),stops.Get(),&v.spectrum));
}

float ease(float x) {
  x=std::clamp(x,0.f,1.f);
  return x*x*(3-2*x);
}
float mix(float a,float b,float t) { return a+(b-a)*t; }
ID2D1Brush* color(UINT rgb,float opacity) {
  view.brush->SetColor(D2D1::ColorF(rgb,std::clamp(opacity,0.f,1.f)));
  return view.brush.Get();
}
void line(Pt a,Pt b,UINT rgb,float alpha,float weight=1.f) {
  view.rt->DrawLine(a,b,color(rgb,alpha),weight);
}
void dot(float x,float y,float radius,UINT rgb,float alpha) {
  view.rt->FillEllipse({{x,y},radius,radius},color(rgb,alpha));
}
void rounded(Box box,float r,UINT rgb,float alpha,float stroke=0) {
  const auto shape=D2D1::RoundedRect(box,r,r);
  if (stroke) view.rt->DrawRoundedRectangle(shape,color(rgb,alpha),stroke);
  else view.rt->FillRoundedRectangle(shape,color(rgb,alpha));
}
void glass(Box box,float r,float alpha,float hover) {
  for (int i=1;i<=9;++i) {
    float d=i*.86f;
    rounded({box.left-d,box.top+4-d,box.right+d,box.bottom+4+d},r+d,0x020c20,.044f*alpha);
  }
  ComPtr<ID2D1RoundedRectangleGeometry> mask;
  if (SUCCEEDED(view.factory->CreateRoundedRectangleGeometry(D2D1::RoundedRect(box,r,r),&mask))) {
    view.rt->PushLayer(D2D1::LayerParameters(box,mask.Get()),view.layer.Get());
    view.rt->DrawBitmap(view.frost.Get(),D2D1::RectF(0,0,width,height),alpha);
    view.rt->PopLayer();
  }
  rounded(box,r,0x0d2148,(r>15?.73f:.51f)*alpha);
  rounded(box,r,0x91caff,(.05f+hover*.14f)*alpha);
  if (r<=15) {
    view.sheen->SetStartPoint({0,box.top});
    view.sheen->SetEndPoint({0,box.bottom});
    view.sheen->SetOpacity(alpha);
    view.rt->FillRoundedRectangle(D2D1::RoundedRect(box,r,r),view.sheen.Get());
  }
  rounded(box,r,0xcceaff,(.41f+hover*.27f)*alpha,.85f);
}

IDWriteTextFormat* format(float size,bool medium) {
  auto& v=view;
  for (auto& f:v.formats) if (f.size==size && f.medium==medium) return f.font.Get();
  ComPtr<IDWriteTextFormat> font;
  if (FAILED(v.write->CreateTextFormat(v.family,nullptr,medium ? DWRITE_FONT_WEIGHT_MEDIUM :
       DWRITE_FONT_WEIGHT_NORMAL,DWRITE_FONT_STYLE_NORMAL,DWRITE_FONT_STRETCH_NORMAL,
       size,L"zh-CN",&font))) return nullptr;
  font->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
  font->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
  v.formats.push_back({size,medium,font});
  return font.Get();
}
void label(const wstring& text,Box box,float size,float alpha,bool medium=false,
           bool path=false,bool left=false,UINT ink=0xffffff) {
  if (alpha<=0) return;
  auto font=format(size,medium);
  ComPtr<IDWriteTextLayout> layout;
  if (!font || FAILED(view.write->CreateTextLayout(text.c_str(),static_cast<UINT32>(text.size()),
      font,box.right-box.left,box.bottom-box.top,&layout))) return;
  layout->SetTextAlignment(left ? DWRITE_TEXT_ALIGNMENT_LEADING : DWRITE_TEXT_ALIGNMENT_CENTER);
  if (path) {
    DWRITE_TRIMMING trim{DWRITE_TRIMMING_GRANULARITY_CHARACTER,L'\\',1};
    ComPtr<IDWriteInlineObject> sign;
    if (SUCCEEDED(view.write->CreateEllipsisTrimmingSign(font,&sign))) layout->SetTrimming(&trim,sign.Get());
  }
  view.rt->DrawTextLayout({box.left,box.top+1},layout.Get(),color(0x000d23,.60f*alpha),D2D1_DRAW_TEXT_OPTIONS_CLIP);
  view.rt->DrawTextLayout({box.left,box.top},layout.Get(),color(ink,alpha),D2D1_DRAW_TEXT_OPTIONS_CLIP);
}

void atmosphere(float t) {
  for (int i=0;i<34;++i) {
    float x=23.f+(i*157)%714,y=14.f+(i*79)%202;
    if ((x>308 && x<452) || (x>656 && y<58)) continue;
    float glow=.38f+.30f*std::sin(t*.97f+i*2.2f);
    dot(x,y,1.9f,0xbbdcff,.14f*glow);
    dot(x,y,.78f,0xeaf6ff,glow);
  }
  if (!view.animate) return;
  float phase=std::fmod(t+7.f,16.f);
  if (phase<1.62f) {
    float x=622-128*phase,y=36+51*phase,a=.77f*std::sin(phase*1.939f);
    for(int i=0;i<20;++i)
      line({x+5*i,y-2*i},{x+5*i+5,y-2*i-2},0xcbe9ff,a*(1-i*.05f));
    dot(x,y,1.4f,0xffeaff,a);
  }
  for(int i=0;i<19;++i) {
    float x=(i%2?533.f:31.f)+(i*59)%166+4*std::sin(t*.54f+i),y=345.f+(i*31)%59;
    line({x,y},{x+12+i%9,y},0xffcee0,.075f+.06f*std::sin(t*.84f+i));
  }
}

void options(float a) {
  const auto& v=view;
  glass({149,157,611,307},18,a*.91f,0);
  label(v.locked?L"更新至当前安装位置":L"安装位置",{175,168,585,200},13,a,false,false,true,0xcfe4ff);
  rounded({166,202,594,242},10,0x07162d,.46f*a);
  rounded({166,202,594,242},10,0xcbe4ff,.19f*a,1);
  label(v.directory,{177,202,v.locked?584.f:552.f,242},13,a,false,true,true);
  if (!v.locked) {
    rounded({558,205,592,239},8,0xb6dfff,.21f*v.hover[browse]*a);
    rounded({566,217,584,229},2,0xd5f0ff,a,1.35f);
    line({566,217},{567,214},0xd5f0ff,a,1.35f);
    line({567,214},{573,214},0xd5f0ff,a,1.35f);
    line({573,214},{576,217},0xd5f0ff,a,1.35f);
  }
  label(L"在「打开方式」和系统默认应用中显示 Vela",{175,251,538,296},13,a,false,false,true);
  rounded({551,264,585,283},9.5f,0xcce6ff,(.23f+.2f*v.hover[associate])*a);
  rounded({551,264,585,283},9.5f,0x72e5ff,v.toggle*a);
  dot(561+14*v.toggle,273.5f,6.5f,v.toggle>.5f?0x102749:0xffffff,a);
}

void draw() {
  auto& v=view;
  auto rt=v.rt.Get();
  const bool welcome=v.page==Page::welcome,finish=v.page==Page::finish;
  const float age=v.age,step=v.elapsed;
  const float move=welcome?0.f:ease(step/(finish?400.f:360.f));
  const float compact=ease(v.expansion);
  const float blend=welcome?1.f:finish?move:1-move;
  const float actions=welcome?ease((age-300)/300):1;
  rt->SetTransform(D2D1::Matrix3x2F::Scale(v.scale,v.scale));
  rt->Clear(D2D1::ColorF(0x050f24));
  rt->DrawBitmap(v.lake.Get(),D2D1::RectF(0,0,width,height),.95f*ease(age/200));
  atmosphere(v.animate?age*.001f:0.f);
  rounded({.5f,.5f,width-.5f,height-.5f},16,0xd9eaff,.42f,.85f);
  rounded(area(minimize),8,0xbadfff,v.hover[minimize]*.17f);
  line({691.5f,26.5f},{704.5f,26.5f},0xffffff,.91f,1.3f);
  if(welcome || finish) {
    rounded(area(closeView),8,0xff7993,v.hover[closeView]*.58f);
    line({724.5f,20.5f},{735.5f,31.5f},0xffffff,.91f,1.35f);
    line({724.5f,31.5f},{735.5f,20.5f},0xffffff,.91f,1.35f);
  }

  const float rise=ease((age-60)/320), title=ease((age-160)/260);
  const float offset=welcome?0.f:finish?19*(1-move):19*move;
  const float y=mix(83+offset,26,compact)+7*(1-rise);
  const float r=mix(38,25,compact);
  Box logo{380-r,y,380+r,y+2*r};
  rt->DrawBitmap(v.logo.Get(),logo,rise);
  if (age>220 && age<560) {
    float x=logo.left-14+(2*r+28)*(age-220)/340;
    rt->PushAxisAlignedClip({logo.left+5,y+7,logo.right-5,logo.bottom-7},D2D1_ANTIALIAS_MODE_ALIASED);
    for (int i=-9;i<=9;++i) line({x+i+9,y},{x+i-9,y+2*r},i<0?0x83efff:0xffbce5,
                                     .10f*(1-std::abs(i)/10.f),1.4f);
    rt->PopAxisAlignedClip();
  }
  const float ty=mix(195+offset,96,compact)+4*(1-title);
  auto center=Pt{380,ty};
  rt->SetTransform(D2D1::Matrix3x2F::Scale(1-.32f*compact,1-.32f*compact,center)*
                   D2D1::Matrix3x2F::Scale(v.scale,v.scale));
  label(L"Vela",{267,ty-32,493,ty+32},38,title,true);
  rt->SetTransform(D2D1::Matrix3x2F::Scale(v.scale,v.scale));
  label(L"v"+v.version,{277,ty+25,483,ty+51},13,title*(welcome?1:finish?0:blend)*(1-compact),false,false,false,0xd8e7ff);
  if (finish) label(L"安装完成",{255,223,505,260},16,move,true);
  if (compact>0) options(compact*actions);

  const float h=v.hover[install], s=1-.03f*ease(v.down);
  const float half=mix(152,105*s,blend),high=mix(2.5f,23*s,blend);
  const float cy=mix(356.5f,360,blend);
  Box button{380-half,cy-high,380+half,cy+high};
  if(blend>0) {
    glass(button,mix(2.5f,15,blend),blend*actions,h);
    const float text=actions*ease((blend-.54f)/.46f);
    label(finish?L"启动 Vela":L"安装 Vela",{292,336,436,382},16,text,true);
    float x=420+4*h;
    line({x-7,360},{x+7,360},0xffffff,text,1.45f);
    line({x+1,354},{x+7,360},0xffffff,text,1.45f);
    line({x+1,366},{x+7,360},0xffffff,text,1.45f);
  }
  if (!welcome && blend<1) {
    float alpha=1-blend;
    rounded(button,high,0xe1ecff,.39f*alpha);
    float length=2*half*v.percent*.01f;
    if(length>0) {
      v.spectrum->SetOpacity(alpha);
      float radius=(std::min)(high,length*.5f);
      rt->FillRoundedRectangle(D2D1::RoundedRect({button.left,button.top,button.left+length,button.bottom},
                               radius,radius),v.spectrum.Get());
    }
    label(L"正在安装  "+std::to_wstring(static_cast<int>(v.percent))+L"%",{230,376,530,409},14,alpha);
  }
  if (finish) label(L"稍后启动",area(later),13,(.85f+.15f*v.hover[later])*move);
  else {
    const float a=actions*blend;
    label(v.directory,{180,389,580,417},12.5f,a*(1-compact),false,true,false,0xe4efff);
    label(v.expanded?L"收起选项":L"安装选项",{274,422,362,460},13,a*(.87f+.13f*v.hover[customize]));
    float d=2.2f*(1-2*compact);
    line({357,441-d},{362,441+d},0xffffff,a*.89f,1.15f);
    line({362,441+d},{367,441-d},0xffffff,a*.89f,1.15f);
    dot(387,441,1.35f,0xc7deff,.89f*a);
    label(L"许可协议",area(license),13,a*(.87f+.13f*v.hover[license]));
    for(int id:{customize,license}) {
      auto b=area(id);
      line({b.left+19,b.bottom-6},{b.right-19,b.bottom-6},0xc4eaff,v.hover[id]*a*.82f);
    }
  }
  if (v.focus) {
    auto b=area(v.focus);
    rounded({b.left-2,b.top-2,b.right+2,b.bottom+2},v.focus==install?17.f:9.f,0xb2f2ff,.95f,1.4f);
  }
}

bool visible(int id) {
  switch (id) {
    case minimize: return true;
    case closeView: case install: return view.page != Page::progress;
    case customize: case license: return view.page == Page::welcome;
    case browse: return view.expanded && !view.locked;
    case associate: return view.expanded;
    case later: return view.page == Page::finish;
  }
  return false;
}

bool render() {
  if (view.failed) return false;
  for (int attempt=0;attempt<3;++attempt) {
    if (attempt || !view.rt) {
      if (attempt==2) view.software=true;
      if (!initDevice()) { view.rt.Reset(); continue; }
    }
    view.rt->BeginDraw();
    draw();
    if (SUCCEEDED(view.rt->EndDraw())) return true;
  }
  // Defer destruction until after EndPaint / button notification returns.
  view.failed=true;
  PostMessageW(view.window,recoverNative,0,0);
  return false;
}

void tooltip() {
  if (!view.tip) return;
  TOOLINFOW tool{sizeof(tool)};
  tool.hwnd=view.window;
  tool.uId=1;
  tool.uFlags=TTF_SUBCLASS|TTF_TRANSPARENT;
  tool.lpszText=view.directory.data();
  tool.rect=view.expanded ? RECT{pixels(166),pixels(202),pixels(view.locked?594.f:554.f),pixels(242)}
                           : RECT{pixels(180),pixels(389),pixels(580),pixels(417)};
  SendMessageW(view.tip,TTM_DELTOOLW,0,reinterpret_cast<LPARAM>(&tool));
  if (view.page==Page::welcome) SendMessageW(view.tip,TTM_ADDTOOLW,0,reinterpret_cast<LPARAM>(&tool));
}

bool showPage(Page page) {
  view.page=page;
  view.transition=GetTickCount64();
  view.elapsed=view.animate?0.f:1000.f;
  view.expanded=false;
  view.focus=view.hovered=view.pressed=0;
  view.down=0;
  if (page==Page::finish) { view.percent=100; view.expansion=0; }
  if (!view.animate) view.expansion=0;
  tooltip();
  for(int id=install;id<=later;++id) {
    HWND button=GetDlgItem(view.window,id);
    if(id==install) SetWindowTextW(button,page==Page::finish?L"启动 Vela":L"安装 Vela");
    ShowWindow(button,visible(id)?SW_SHOWNA:SW_HIDE);
  }
  SetWindowPos(view.window,HWND_TOP,0,0,0,0,SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE|SWP_SHOWWINDOW);
  if(page!=Page::progress) SetFocus(GetDlgItem(view.window,install));
  return render();
}

void chooseFolder() {
  IFileOpenDialog* picker{};
  if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&picker)))) {
    MessageBoxW(view.parent, L"无法打开文件夹选择器。", L"Vela", MB_ICONWARNING);
    return;
  }
  picker->SetTitle(L"选择安装目录，程序将放入 Vela 子目录");
  picker->SetOptions(FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR);
  IShellItem* folder{};
  if (SUCCEEDED(picker->Show(view.parent)) && SUCCEEDED(picker->GetResult(&folder))) {
    PWSTR selected{};
    if (SUCCEEDED(folder->GetDisplayName(SIGDN_FILESYSPATH,&selected))) {
      wstring path(selected);
      CoTaskMemFree(selected);
      if (path.back() == L'\\') path.pop_back();
      if (_wcsicmp(path.substr(path.find_last_of(L'\\')+1).c_str(),L"Vela") != 0) path += L"\\Vela";
      // CheckOwnedDirectory in NSIS distinguishes an interrupted first install
      // from unrelated files. Keep that decision identical across UI and /S.
      if (path.size() > 200 || path[1] != L':') {
        MessageBoxW(view.parent, L"请选择路径较短的本地目录。",L"Vela",MB_ICONWARNING);
      } else {
        view.directory = path;
      }
    }
    folder->Release();
  }
  picker->Release();
}

void showLicense() {
  HANDLE file = CreateFileW(view.licenseFile.c_str(), GENERIC_READ, FILE_SHARE_READ,
                            nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  char bytes[8192]{};
  DWORD count = 0;
  if (ReadFile(file, bytes, sizeof(bytes)-1, &count, nullptr) && count) {
    wchar_t text[8192]{};
    if (MultiByteToWideChar(CP_UTF8,0,bytes,-1,text,8192))
      MessageBoxW(view.parent, text, L"Vela · 许可协议", MB_OK);
  }
  CloseHandle(file);
}

void click(int id) {
  if (view.failed || !visible(id)) return;
  switch (id) {
    case minimize: ShowWindow(view.parent,SW_MINIMIZE); return;
    case later: case closeView:
      if (view.page == Page::welcome) {
        PostMessageW(view.parent,WM_CLOSE,0,0);
        return;
      }
      [[fallthrough]];
    case install:
      if (view.page == Page::finish)
        SendMessageW(view.run,BM_SETCHECK,id == install ? BST_CHECKED : BST_UNCHECKED,0);
      PostMessageW(GetDlgItem(view.parent,IDOK),BM_CLICK,0,0);
      return;
    case customize:
      view.expanded = !view.expanded;
      SetWindowTextW(GetDlgItem(view.window,id),view.expanded?L"收起选项":L"安装选项");
      tooltip();
      if (!view.animate) view.expansion=view.expanded?1.f:0.f;
      // ShowWindow can paint a newly visible button synchronously.
      render();
      for (int i : {browse,associate}) ShowWindow(GetDlgItem(view.window,i),visible(i) ? SW_SHOWNA : SW_HIDE);
      return;
    case associate:
      view.associated = !view.associated;
      if (!view.animate) view.toggle=view.associated?1.f:0.f;
      SetWindowTextW(GetDlgItem(view.window,id), view.associated ? L"已选择文件关联" : L"未选择文件关联");
      break;
    case browse: chooseFolder(); tooltip(); break;
    case license: showLicense(); break;
  }
  render();
}


bool approach(float& x,float target,float delta) {
  if (x==target) return false;
  x+=std::clamp(target-x,-delta,delta);
  return true;
}

void tick() {
  auto& v=view;
  if(IsIconic(v.parent)) return;
  if(GetWindow(v.window,GW_HWNDPREV))
    SetWindowPos(v.window,HWND_TOP,0,0,0,0,SWP_NOSIZE|SWP_NOMOVE|SWP_NOACTIVATE);
  const auto now=GetTickCount64();
  const float dt=v.animate?static_cast<float>(now-v.last):1000;
  v.last=now;
  v.age=v.animate?static_cast<float>(now-v.start):1000;
  v.elapsed=v.animate?static_cast<float>(now-v.transition):1000;
  POINT pt{};
  GetCursorPos(&pt);
  ScreenToClient(v.window,&pt);
  HWND under=ChildWindowFromPointEx(v.window,pt,CWP_SKIPINVISIBLE);
  int hover=under?GetDlgCtrlID(under):0;
  HWND current=GetFocus();
  // InstFiles can focus its parked status label after the page callback.
  // Only reclaim our own parked controls in the active, unblocked wizard.
  if (v.page==Page::progress && current && GetPropW(current,clippedControl)==v.window &&
      IsChild(v.parent,current) && GetForegroundWindow()==v.parent &&
      GetActiveWindow()==v.parent && IsWindowEnabled(v.parent)) {
    SetFocus(GetDlgItem(v.window,minimize));
    current=GetFocus();
  }
  int focus=GetDlgCtrlID(current);
  if(!visible(focus) || (SendMessageW(v.window,WM_QUERYUISTATE,0,0)&UISF_HIDEFOCUS)) focus=0;
  bool active=v.age<650 || v.elapsed<440;
  bool dirty=focus!=v.focus || v.hovered!=hover;
  v.hovered=hover;
  v.focus=focus;
  for(int i=install;i<=later;++i)
    active|=approach(v.hover[i],hover==i?1.f:0.f,dt/(hover==i?180:220));
  const bool pressed=v.pressed==install || (v.animate && now<v.pressUntil);
  active|=approach(v.down,pressed?1.f:0.f,dt/(pressed?90:180));
  active|=approach(v.expansion,v.expanded?1.f:0.f,dt/(v.expanded?320:260));
  active|=approach(v.toggle,v.associated?1.f:0.f,dt/170);
  if(v.page==Page::progress && IsWindow(v.progress)) {
    const auto limit=SendMessageW(v.progress,PBM_GETRANGE,FALSE,0);
    const auto pos=SendMessageW(v.progress,PBM_GETPOS,0,0);
    if(limit>0) {
      const float value=std::clamp(100.f*static_cast<float>(pos)/static_cast<float>(limit),0.f,100.f);
      // DetailPrint may briefly regress. Only Finish confirms completion.
      v.measured=(std::max)(v.measured,(std::min)(99.99f,value));
      float distance=v.measured-v.percent;
      if (distance>0) {
        v.percent+=v.animate && distance>.025f ? distance*(1-std::exp(-dt/75.f)) : distance;
        active=true;
      }
    }
  }
  UINT interval=v.animate && active?activePeriod:v.page==Page::progress?34:66;
  if(v.period!=interval && SetTimer(v.window,timer,interval,nullptr)) v.period=interval;
  if(v.animate || active || dirty) render();
}

void cleanup(bool fallback);

void wake() {
  if (view.period!=activePeriod && SetTimer(view.window,timer,activePeriod,nullptr)) {
    view.period=activePeriod;
    view.last=GetTickCount64();
  }
}

LRESULT CALLBACK buttonInput(HWND button,UINT message,WPARAM w,LPARAM l,UINT_PTR,DWORD_PTR) {
  switch (message) {
    case WM_GETDLGCODE:
      if (w==VK_RETURN || w==VK_TAB) return DLGC_WANTMESSAGE;
      break;
    case WM_KEYDOWN:
      if (w==VK_RETURN) {
        if (!(l & (1L<<30))) SendMessageW(button,BM_CLICK,0,0);
        return 0;
      }
      if (w==VK_TAB) {
        SendMessageW(view.window,WM_CHANGEUISTATE,MAKEWPARAM(UIS_CLEAR,UISF_HIDEFOCUS),0);
        SetFocus(GetNextDlgTabItem(view.window,button,GetKeyState(VK_SHIFT)<0));
        wake();
        return 0;
      }
      break;
    case WM_MOUSEMOVE: case WM_SETFOCUS: case WM_LBUTTONDOWN: wake(); break;
    case WM_SETCURSOR: SetCursor(LoadCursorW(nullptr,IDC_HAND)); return TRUE;
  }
  return DefSubclassProc(button,message,w,l);
}

LRESULT CALLBACK procedure(HWND window,UINT message,WPARAM w,LPARAM l) {
  switch(message) {
    case recoverNative: cleanup(true); return 0;
    case WM_TIMER: tick(); return 0;
    case WM_COMMAND:
      if(HIWORD(w)==BN_CLICKED) click(LOWORD(w));
      return 0;
    case WM_CTLCOLORBTN: return reinterpret_cast<LRESULT>(GetStockObject(NULL_BRUSH));
    case WM_ERASEBKGND: return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      BeginPaint(window,&ps);
      if(view.rt && !IsIconic(view.parent)) render();
      EndPaint(window,&ps);
      return 0;
    }
    case WM_DRAWITEM: {
      // One D2D swap chain paints the whole client. Native buttons own
      // input, tab order, names and state but never blit a second frame.
      const auto item=reinterpret_cast<DRAWITEMSTRUCT*>(l);
      if(item->itemState&ODS_SELECTED) {
        view.pressed=static_cast<int>(item->CtlID);
        if (view.pressed==install) view.pressUntil=GetTickCount64()+90;
        wake();
      }
      else if(static_cast<int>(item->CtlID)==view.pressed) view.pressed=0;
      return TRUE;
    }
    case WM_LBUTTONDOWN:
      ReleaseCapture();
      SendMessageW(view.parent,WM_NCLBUTTONDOWN,HTCAPTION,GetMessagePos());
      return 0;
  }
  return DefWindowProcW(window,message,w,l);
}
// MUI's header and navigation can paint synchronously before a page's show
// hook. Move their drawing origins outside the client area for the whole
// branded session without changing visibility, focus or BM_CLICK handling.
template<size_t N>
bool parkControls(HWND parent,const std::array<int,N>& ids,std::array<POINT,N>& positions) {
  // Account for the page's offset inside the host, including later layout
  // during ShowWindow. Leave one full host width and height as clearance.
  RECT host{};
  if (!GetClientRect(view.parent,&host)) return false;
  for (size_t i=0; i<N; ++i) {
    HWND control=GetDlgItem(parent,ids[i]);
    if (!control) continue;
    RECT bounds{};
    if (!GetWindowRect(control,&bounds)) return false;
    POINT& pos=positions[i];
    pos={bounds.left,bounds.top};
    if (!ScreenToClient(parent,&pos) ||
        !SetPropW(control,clippedControl,view.window) ||
        !SetWindowPos(control,nullptr,bounds.left-bounds.right-host.right-1,
                      bounds.top-bounds.bottom-host.bottom-1,
                      0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE|SWP_NOREDRAW)) return false;
  }
  return true;
}

template<size_t N>
void restoreControls(HWND parent,const std::array<int,N>& ids,const std::array<POINT,N>& positions) {
  if (!view.window || !IsWindow(parent)) return;
  for (size_t i=0; i<N; ++i) {
    HWND control=GetDlgItem(parent,ids[i]);
    if (!control || GetPropW(control,clippedControl)!=view.window) continue;
    RemovePropW(control,clippedControl);
    const POINT& pos=positions[i];
    SetWindowPos(control,nullptr,pos.x,pos.y,0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE);
  }
}

// An empty window region survives MUI's ShowWindow calls.
bool clipControl(HWND control) {
  if (!control || control==view.window || GetParent(control)!=view.parent) return false;
  HRGN empty=CreateRectRgn(0,0,0,0);
  if (!empty) return false;
  // Leave any pre-existing non-default region untouched.
  if (GetWindowRgn(control,empty)==ERROR && SetRectRgn(empty,0,0,0,0) &&
      SetPropW(control,clippedControl,view.window)) {
    if (SetWindowRgn(control,empty,TRUE)) return true;  // System owns the region.
    RemovePropW(control,clippedControl);
  }
  DeleteObject(empty);
  return false;
}

void restoreControl(HWND control) {
  // The page can be destroyed and its HWND recycled before Detach.
  if (control && view.window && GetPropW(control,clippedControl)==view.window) {
    RemovePropW(control,clippedControl);
    SetWindowRgn(control,nullptr,TRUE);
  }
}

bool createView() {
  HIGHCONTRASTW contrast{sizeof(HIGHCONTRASTW)};
  if (SystemParametersInfoW(SPI_GETHIGHCONTRAST,sizeof(contrast),&contrast,0) &&
      (contrast.dwFlags & HCF_HIGHCONTRASTON)) return false;
  BOOL animations = FALSE;
  SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION,0,&animations,0);
  view.animate = animations != FALSE;
  MONITORINFO monitor{sizeof(MONITORINFO)};
  if (!GetMonitorInfoW(MonitorFromWindow(view.parent,MONITOR_DEFAULTTONEAREST),&monitor)) return false;
  auto work=monitor.rcWork;
  auto availableX=work.right-work.left, availableY=work.bottom-work.top;
  HDC dc=GetDC(view.parent);
  float dpi=static_cast<float>(GetDeviceCaps(dc,LOGPIXELSX));
  ReleaseDC(view.parent,dc);
  view.scale=std::min({dpi/96, .95f*availableX/width, .95f*availableY/height});
  const int cx=pixels(width), cy=pixels(height);
  WNDCLASSW wc{};
  wc.lpfnWndProc=procedure;
  wc.hInstance=GetModuleHandleW(nullptr);
  wc.hCursor=LoadCursorW(nullptr,IDC_ARROW);
  wc.lpszClassName=className;
  if (!RegisterClassW(&wc)) return false;
  view.window=CreateWindowExW(WS_EX_CONTROLPARENT,className,L"Vela",
    WS_CHILD|WS_CLIPSIBLINGS,0,0,cx,cy,view.parent,nullptr,wc.hInstance,nullptr);
  if (!view.window) return false;
  if (!initDevice()) {
    view.software=true;
    if (!initDevice()) return false;
  }
  view.tip=CreateWindowExW(WS_EX_TOPMOST,TOOLTIPS_CLASSW,nullptr,WS_POPUP|TTS_ALWAYSTIP|TTS_NOPREFIX,
    CW_USEDEFAULT,CW_USEDEFAULT,CW_USEDEFAULT,CW_USEDEFAULT,view.window,nullptr,wc.hInstance,nullptr);
  SendMessageW(view.tip,TTM_SETMAXTIPWIDTH,0,pixels(640));
  const wchar_t* labels[]={L"安装 Vela",L"安装选项",L"许可协议",L"更改安装位置",L"未选择文件关联",L"最小化",L"关闭",L"稍后启动"};
  for(int id=install; id<=later; ++id) {
    const auto box=area(id);
    HWND button=CreateWindowExW(0,L"BUTTON",labels[id-install],WS_TABSTOP|WS_CHILD|BS_OWNERDRAW,
       pixels(box.left), pixels(box.top), pixels(box.right-box.left), pixels(box.bottom-box.top),
       view.window,reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),wc.hInstance,nullptr);
    if (!button || !SetWindowSubclass(button,buttonInput,1,0)) return false;
  }
  if (!parkControls(view.parent,chrome,view.positions)) return false;
  GetWindowRect(view.parent,&view.previous);
  view.style=static_cast<DWORD>(GetWindowLongW(view.parent,GWL_STYLE));
  SetWindowLongW(view.parent,GWL_STYLE,static_cast<LONG>((view.style & ~removedStyle) | addedStyle));
  SetWindowPos(view.parent,nullptr,work.left+(availableX-cx)/2,work.top+(availableY-cy)/2,
               cx,cy,SWP_NOZORDER|SWP_NOACTIVATE|SWP_FRAMECHANGED);
  HRGN region=CreateRoundRectRgn(0,0,cx+1,cy+1,pixels(32),pixels(32));
  if (region && !SetWindowRgn(view.parent,region,TRUE)) DeleteObject(region);
  view.period=activePeriod;
  if (!SetTimer(view.window,timer,view.period,nullptr)) return false;
  view.start=view.last=GetTickCount64();
  view.age=view.animate?0.f:1000.f;
  return showPage(Page::welcome);
}

// MUI may show the dialog after the page callback. Clip the whole InstFiles
// subtree before that happens, including the status label and details list.
// This leaves the progress bar live for PBM_GETPOS even during extraction.
bool clipInstFiles(HWND bar) {
  if (!bar || !IsChild(view.parent,bar)) return false;
  HWND page=GetParent(bar);
  if (!clipControl(page)) return false;
  view.progressPage=page;
  view.progress=bar;
  // The list's non-client scrollbar can still paint through the page's
  // empty region. Keep the controls outside the page even if MUI moves it.
  return parkControls(page,instFiles,view.progressPositions);
}

void cleanup(bool fallback) {
  restoreControls(view.progressPage,instFiles,view.progressPositions);
  restoreControl(view.progressPage);
  restoreControl(view.finishPage);
  restoreControls(view.parent,chrome,view.positions);
  if (IsWindow(view.tip)) DestroyWindow(view.tip);
  if (IsWindow(view.window)) DestroyWindow(view.window);
  UnregisterClassW(className,GetModuleHandleW(nullptr));
  if (view.style && IsWindow(view.parent)) {
    SetWindowRgn(view.parent,nullptr,FALSE);
    // Attach can run before the first ShowWindow. Preserve MUI's current
    // visibility and enabled state when returning to the native abort page.
    constexpr DWORD mask=removedStyle | addedStyle;
    const DWORD live=static_cast<DWORD>(GetWindowLongW(view.parent,GWL_STYLE));
    SetWindowLongW(view.parent,GWL_STYLE,static_cast<LONG>((live & ~mask) | (view.style & mask)));
    const auto& r=view.previous;
    SetWindowPos(view.parent,nullptr,r.left,r.top,r.right-r.left,r.bottom-r.top,
                 SWP_FRAMECHANGED|SWP_NOZORDER|SWP_NOACTIVATE|SWP_NOREDRAW);
    // MUI sets the abort heading after its leave callback. Queue the full
    // repaint for that state and avoid flashing native controls on exit.
    if (fallback)
      RedrawWindow(view.parent,nullptr,nullptr,RDW_INVALIDATE|RDW_ERASE|RDW_FRAME|RDW_ALLCHILDREN);
  }
  bool com=view.com;
  view=View{};
  if (com) CoUninitialize();
}
}  // namespace

// NSIS x86 Unicode ABI. Inputs/outputs use $R0..$R3, at register indices 10..13.
// All calls are /NOUNLOAD until .onGUIEnd tears down the controls and graphics resources.
#define VELA_PAGE(name) extern "C" __declspec(dllexport) void __cdecl name( \
  [[maybe_unused]] HWND parent, [[maybe_unused]] int size, \
  [[maybe_unused]] wchar_t* vars, void*, void*)

VELA_PAGE(Attach) {
  auto r0=vars+10*size;
  wstring dir=r0;
  *r0=0;
  view.parent=parent;
  view.version=r0+size;
  view.directory=r0+size*2;
  view.locked=*(r0+size*3)!=0;
  view.licenseFile=dir+L"\\Vela-License.txt";
  view.assets=dir;
  view.com=SUCCEEDED(CoInitializeEx(nullptr,COINIT_APARTMENTTHREADED));
  if (FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,view.factory.GetAddressOf())) ||
      FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED,__uuidof(IDWriteFactory),
               reinterpret_cast<IUnknown**>(view.write.GetAddressOf()))) ||
      FAILED(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&view.wic)))) {
    cleanup(true);
    return;
  }
  ComPtr<IDWriteFontCollection> fonts;
  UINT32 index{};
  BOOL exists{};
  if (SUCCEEDED(view.write->GetSystemFontCollection(&fonts)) &&
      SUCCEEDED(fonts->FindFamilyName(L"Segoe UI Variable Display",&index,&exists)) && exists)
    view.family=L"Segoe UI Variable Display";
  if (!createView()) {
    cleanup(true);
    return;
  }
  wcscpy_s(r0,size,L"ready");
}
VELA_PAGE(Options) {
  if (!view.window || view.failed) { vars[10*size]=0; return; }
  wcscpy_s(vars+10*size,size,view.directory.c_str());
  wcscpy_s(vars+11*size,size,view.associated ? L"1" : L"0");
}
VELA_PAGE(Progress) {
  auto r0=vars+10*size;
  if (!view.window || view.failed ||
      !clipInstFiles(reinterpret_cast<HWND>(static_cast<UINT_PTR>(wcstoul(r0,nullptr,10))))) {
    cleanup(true);
    *r0=0;
    return;
  }
  if (!showPage(Page::progress)) { cleanup(true); *r0=0; return; }
  wcscpy_s(r0,size,L"ready");
}
VELA_PAGE(Finish) {
  if (!view.window || view.failed) { cleanup(true); vars[10*size]=0; return; }
  view.run=reinterpret_cast<HWND>(static_cast<UINT_PTR>(wcstoul(vars+10*size,nullptr,10)));
  // The MUI show callback precedes nsDialogs::Show. Keep the Run checkbox
  // active for the regular finish action without exposing the native page.
  view.finishPage=reinterpret_cast<HWND>(static_cast<UINT_PTR>(wcstoul(vars+11*size,nullptr,10)));
  if (!clipControl(view.finishPage)) {
    cleanup(true);
    vars[10*size]=0;
    return;
  }
  if (!showPage(Page::finish)) { cleanup(true); vars[10*size]=0; return; }
  wcscpy_s(vars+10*size,size,L"ready");
}
// Only an aborted progress page detaches before .onGUIEnd.
VELA_PAGE(Detach) { cleanup(view.page==Page::progress); }
