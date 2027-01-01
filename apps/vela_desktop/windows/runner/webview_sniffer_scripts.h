#ifndef RUNNER_WEBVIEW_SNIFFER_SCRIPTS_H_
#define RUNNER_WEBVIEW_SNIFFER_SCRIPTS_H_

#include <cwchar>
#include <string>
#include <vector>

#include "webview_media_url_classifier.h"

namespace vela_sniffer {

using vela_webview_internal::AsciiLower;
using vela_webview_internal::IsBlockedWebViewHost;

// Installed once on a fresh controller. The bounded registry belongs to
// the document, including cross-origin children, and dies on navigation.
// No source objects, bytes, cookies or session identifiers are retained.
constexpr wchar_t kMediaSourceScript[] = LR"(
  (() => {
    if (!window.MediaSource || !URL.createObjectURL) return;
    const urls = new Set();
    const create = URL.createObjectURL;
    URL.createObjectURL = new Proxy(create, {
      apply(target, receiver, args) {
        const url = Reflect.apply(target, receiver, args);
        if (args[0] instanceof MediaSource) {
          if (urls.size >= 64) urls.delete(urls.values().next().value);
          urls.add(url);
        }
        return url;
      }
    });
    window.__velaIsMediaSource = url => urls.has(url);
  })()
)";

constexpr wchar_t kMediaScript[] =
    L"(function(){"
    L"var out=[],iframeUrls=[];"
    L"function add(u){if(out.length>=64||typeof u!=='string')return;u=u.trim();"
    L"if(u.length<=4096&&/^https?:\\/\\//i.test(u)&&out.indexOf(u)<0)out.push(u);}"
    L"var videos=document.querySelectorAll('video');"
    L"for(var i=0;i<videos.length;i++){add(videos[i].currentSrc);"
    L"add(videos[i].src);"
    L"try{add(videos[i].getAttribute('src'));}catch(e){}"
    L"var sources=videos[i].querySelectorAll('source');"
    L"for(var j=0;j<sources.length;j++){add(sources[j].src);"
    L"add(sources[j].getAttribute('src'));}}"
    L"var tags=document.querySelectorAll('source');"
    L"for(var k=0;k<tags.length;k++){add(tags[k].src);add(tags[k].getAttribute('src'));}"
    L"var remaining=64;function scan(doc,depth){if(depth>3||!doc||out.length>=64||remaining--<=0)return;"
    L"var lazy=doc.querySelectorAll('video,source');"
    L"for(var j=0;j<lazy.length&&j<64;j++){var e=lazy[j];"
    L"if(e.tagName==='IFRAME')continue;add(e.currentSrc);add(e.src);add(e.getAttribute('data-src'));}"
    L"var nested=doc.querySelectorAll('iframe');"
    L"for(var i=0;i<nested.length&&i<8;i++){try{scan(nested[i].contentDocument,depth+1);}catch(e){}}}"
    L"scan(document,0);"
    L"var frames=document.querySelectorAll('iframe');var scored=[],otherArea=0;"
    L"for(var f=0;f<frames.length;f++){try{var el=frames[f];var src=el.src||'';"
    L"var resolved='';if(src){try{resolved=new URL(src,location.href).href;}catch(e){resolved=src;}}"
    L"if(src){try{var parsed=new URL(src,location.href);"
    L"parsed.searchParams.forEach(function(v){add(v);});}catch(e){}}"
    L"if(resolved.length>4096||!/^https?:\\/\\//i.test(resolved))continue;"
    L"var cls=(typeof el.className==='string')?el.className:'';"
    L"var meta=(resolved+' '+(el.id||'')+' '+cls).toLowerCase();"
    L"var hasKey=/(player|play|video|embed|jx|parse|m3u8|dplayer|artplayer)/i.test(meta);"
    L"var rect=el.getBoundingClientRect?el.getBoundingClientRect():{width:0,height:0};"
    L"var w=rect&&rect.width?rect.width:0;var h=rect&&rect.height?rect.height:0;"
    L"if(w<80||h<80||!el.checkVisibility()||/(^|[ /?#&_.-])(ads?|advert|tracking|analytics|stats)([ /?#&_.-]|$)/.test(meta))continue;"
    L"if(!hasKey){otherArea=Math.max(otherArea,w*h);continue;}"
    L"scored.push({u:resolved,s:Math.min(w*h,900000)});"
    L"}catch(e){}}"
    L"scored.sort(function(a,b){return b.s-a.s;});"
    L"if(scored.length&&otherArea>=scored[0].s)scored=[];"
    L"for(var si=0;si<scored.length&&si<16;si++){iframeUrls.push(scored[si].u);add(scored[si].u);}"
    L"try{var media=document.querySelectorAll('[data-src]:not(iframe),div[data-url]');"
    L"for(var d=0;d<media.length;d++){add(media[d].getAttribute('data-src'));"
    L"add(media[d].getAttribute('data-url'));}}catch(e){}"
    L"try{var res=performance.getEntriesByType('resource')||[];"
    L"for(var r=0;r<res.length;r++){var n=res[r]&&res[r].name;"
    L"if(typeof n==='string'&&/[.](m3u8|mp4|webm|flv)([?#]|$)/i.test(n))add(n);}}catch(e){}"
    LR"(
      const list=Array.from(videos);
      const blobs=list.filter(v=>/^blob:/i.test(v.currentSrc||v.src)).length;
      const streams=list.filter(v=>!!v.srcObject).length;
      const mse=list.filter(v=>(window.MediaSource && v.srcObject instanceof MediaSource) ||
          window.__velaIsMediaSource?.(v.currentSrc||v.src)).length;
      const ready=list.reduce((n,v)=>v.error || v.ended || !(v.currentSrc||v.srcObject) ||
        !v.videoWidth || !v.videoHeight ||
        v.clientWidth<80 || v.clientHeight<80 ? n : Math.max(n,v.readyState),0);
      const state=!list.length?'no_video':list.some(v=>!v.paused)?'play_started':
        list.find(v=>v.__velaOutcome)?.__velaOutcome || (ready?'paused':'initializing');
      // A network response may be a pre-roll. Correlate the primary
      // visible, advancing video with its URL or an opaque MSE source.
      const area=v=>v.clientWidth*v.clientHeight;
      const main=list.filter(v=>(v.currentSrc||v.srcObject) && v.videoWidth && v.videoHeight &&
        v.clientWidth>=240 && v.clientHeight>=135 && v.readyState>=2 &&
        !v.error && !v.ended && getComputedStyle(v).visibility==='visible')
        .sort((a,b)=>area(b)-area(a))[0];
      const mainSrc=main && (main.srcObject ? 'srcObject' : main.currentSrc);
      const playing=main && !main.paused && main.currentTime>0 && mainSrc.length<=4096 &&
        (main.srcObject || /^blob:/i.test(mainSrc) ||
         (Number.isFinite(main.duration) && main.duration>=120)) ? mainSrc : '';
      const short=list.filter(v=>v.currentSrc && v.currentSrc.length<=4096 &&
        v.duration>0 && v.duration<60).slice(0,16).map(v=>v.currentSrc);
      return {mediaUrls:out,iframeUrls:iframeUrls,playback:state,playing,short,
        video:[list.length,blobs,streams,ready,mse].map(String)};
    })())";

// Read only visible blocking controls. Passive script URLs are irrelevant.
inline const std::wstring kVisibleChallenge = LR"JS(
  Array.from(document.querySelectorAll(
    'iframe,form,#challenge-form,.cf-turnstile,.g-recaptcha,.h-captcha,[class*="captcha" i],[id*="captcha" i]'
  )).some(e => {
    if (!e.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
    const mark = ['src','action','id','name','class','title','aria-label','data-sitekey']
        .map(k => e.getAttribute(k)||'').join(' ');
    return /captcha|challenge|turnstile|cloudflare|verif(y|ication)|验证|驗證/i.test(mark) ||
        e.hasAttribute('data-sitekey');
  })
)JS";

inline const std::wstring kPageCaptureScript =
    L"(function(){try{"
    L"var h=document.documentElement&&document.documentElement.outerHTML?"
    L"String(document.documentElement.outerHTML):'';"
    L"var t='';"
    L"try{t=(document.title||'')+'\\n'+((document.body&&typeof document.body.innerText==='string')?"
    L"document.body.innerText:((document.documentElement&&document.documentElement.textContent)||''));}"
    L"catch(e){t=(document.title||'');}"
    L"var r=String(document.readyState||'');"
    L"return [h.slice(0,1048576),t.slice(0,1048576),r,location.href,String(h.length),String(t.length>1048576),String(" + kVisibleChallenge + L")];"
    L"}catch(e){return ['','',''];}})()";

constexpr wchar_t kFramePlayScript[] =
    LR"((function(){
      for (const video of document.querySelectorAll('video')) {
        const src=video.currentSrc||video.src||video.srcObject||'';
        if (!video.paused || video.__velaAttempted===src) continue;
        video.__velaAttempted=src;
        video.__velaOutcome=undefined;
        const rejected = e => {
          if (video.__velaAttempted===src) video.__velaOutcome =
            e && e.name === 'NotAllowedError' ? 'activation_required' : 'play_rejected';
        };
        try { video.play().catch(rejected); } catch (error) { rejected(error); }
      }
    })())";

inline const std::wstring kPlayPromptScript =
    L"(function(){"
    L"if(" + kVisibleChallenge + L"||"
    L"/checking your browser|verify you are human|just a moment|验证/i.test(document.title+' '+document.body.innerText))return 0;"
    L"var clicked=0;"
    L"try{var nodes=document.querySelectorAll('button,[role=button],a,div,span');"
    L"var count=0;"
    L"for(var i=0;i<nodes.length&&count<4;i++){var el=nodes[i];"
    L"if(!el||el.offsetParent===null||el.closest('form'))continue;"
    L"var cls=(typeof el.className==='string')?el.className:'';"
    L"var id=el.id||'';var aria=(el.getAttribute&&el.getAttribute('aria-label'))||'';"
    L"var text=String(el.innerText||el.textContent||'').trim();"
    L"if(text.length>20)continue;"
    L"var marker=(cls+' '+id+' '+aria+' '+text).toLowerCase();"
    L"if(/(play[-_ ]?(btn|button|icon)|big[-_]?play|player[-_]?play|video[-_]?play)/.test(marker)"
    L"||text==='播放'||/^play$/i.test(text)){"
    L"try{el.click();clicked++;count++;}catch(e){}}}}catch(e){}"
    L"return clicked;})()";

inline const std::wstring kChallengeScript =
    L"(function(){var t=(document.title||'');"
    L"var b=(document.body&&document.body.innerText)?"
    L"document.body.innerText.slice(0,4096):'';"
    L"var v=(document.querySelector('video')!=null)?'1':'0';"
    L"var blocked=" + kVisibleChallenge + L";"
    L"return (blocked?'B':v)+'\\n'+t+'\\n'+b;})()";

// Manual confirmation must be conclusive. Exhausted traversal budgets leave
// the window open. Never return frame URLs, text or form values to the host.
inline const std::wstring kManualChallengeScript = LR"JS(
(function() {
  let remaining = 16384;
  function hasChallengeInDoc(doc, depth = 0) {
    const text = ((doc.title||'').slice(0,4096) + ' ' + (doc.body?.innerText || '').slice(0,4096))
        .replace(/\/cdn-cgi\/challenge-platform\/scripts\/jsd\//gi, ' ');
    if (/checking your browser|verify you are human|human verification|attention required|just a moment|captcha|cf-chl|challenge-platform|h-captcha|请完成验证|請完成驗證|人机验证|人機驗證|安全验证|安全驗證|访问验证|訪問驗證/i.test(text) ||
        /sorry, you have been blocked|you are unable to access|error 1020/i.test(text)) return true;
    const walker = doc.createTreeWalker(doc, NodeFilter.SHOW_ELEMENT);
    for (let e; (e = walker.nextNode());) {
      if (--remaining < 0) return true;
      const frame = e.localName === 'iframe' || e.localName === 'frame';
      if (!frame && !e.matches('form,[id],[class],[data-sitekey],[name],[aria-label],[title],[action]')) continue;
      if (!e.checkVisibility({opacityProperty:true,visibilityProperty:true})) continue;
      const rect = e.getBoundingClientRect();
      if (!rect.width || !rect.height || (frame && (!e.clientWidth || !e.clientHeight))) continue;
      const mark = ['src','action','id','name','class','title','aria-label']
          .map(k => (e.getAttribute(k)||'').slice(0,1024)).join(' ');
      if (/captcha|challenge|turnstile|cloudflare|cf-chl|verif(y|ication)|验证|驗證/i.test(mark) ||
          e.hasAttribute('data-sitekey')) return true;
      if (!frame) continue;
      let child;
      try { child = e.contentDocument; } catch (_) { continue; }
      if (child && (depth >= 4 || child.readyState === 'loading' || hasChallengeInDoc(child, depth+1))) return true;
    }
    return false;
  }
  return hasChallengeInDoc(document) ? 'B\n' : '0\n';
})()
)JS";

bool IsAdOrTrackerUrl(const std::wstring& uri);

inline bool BlockEmbeddedScript(bool enabled, const std::wstring& uri) {
  return enabled && IsAdOrTrackerUrl(uri);
}

inline bool ValidateFollowIframeUrl(const std::wstring& url,
                             const std::wstring& current_url) {
  if (!vela_webview_internal::ValidateWebViewUrl(url) || url == current_url ||
      IsAdOrTrackerUrl(url) || vela_webview_internal::IsUnsupportedMedia(url, L"") ||
      vela_webview_internal::ClassifyMediaUrl(url, L"").has_value()) {
    return false;
  }
  const std::wstring lower = AsciiLower(url);
  static const wchar_t* const kStaticExt[] = {
      L".js",  L".css", L".png", L".jpg", L".jpeg", L".gif",
      L".webp", L".svg", L".ico", L".woff", L".woff2", L".ttf",
      L".json", L".xml",
  };
  const size_t scheme_end = lower.find(L"://");
  const size_t authority_start =
      scheme_end == std::wstring::npos ? 8 : scheme_end + 3;
  const size_t path_end = lower.find_first_of(L"?#", authority_start);
  const std::wstring path = path_end == std::wstring::npos
                                ? lower.substr(authority_start)
                                : lower.substr(authority_start,
                                               path_end - authority_start);
  for (const wchar_t* ext : kStaticExt) {
    const size_t len = wcslen(ext);
    if (path.size() >= len && path.compare(path.size() - len, len, ext) == 0) {
      return false;
    }
  }
  std::wstring host;
  if (!vela_webview_internal::ParseWebViewHost(url, &host) ||
      IsBlockedWebViewHost(host)) {
    return false;
  }
  return true;
}

inline bool ContainsChallengeMarker(const std::wstring& text, int http_status,
                                    bool challenge_header, bool blocking_dom) {
  if (challenge_header || blocking_dom) return true;
  static const wchar_t* const kMarkers[] = {
      L"just a moment",
      L"checking your browser",
      L"cf-chl",
      L"challenge-platform",
      L"g-recaptcha",
      L"h-captcha",
      L"verify you are human",
      L"human verification",
      L"attention required",
      L"\u4EBA\u673A\u9A8C\u8BC1",
      L"\u5B89\u5168\u9A8C\u8BC1",
      L"\u8BBF\u95EE\u9A8C\u8BC1",
      L"\u8BF7\u5B8C\u6210\u9A8C\u8BC1",
  };
  std::wstring lower = AsciiLower(text);
  if (http_status == 200) {
    constexpr wchar_t passive[] = L"/cdn-cgi/challenge-platform/scripts/jsd/";
    size_t at = 0;
    while ((at = lower.find(passive, at)) != std::wstring::npos) {
      lower.replace(at, std::size(passive) - 1, L" ");
      ++at;
    }
  }
  for (const wchar_t* marker : kMarkers) {
    if (lower.find(marker) != std::wstring::npos) return true;
  }
  return false;
}

inline bool ContainsHardBlockMarker(const std::wstring& text) {
  static const wchar_t* const kMarkers[] = {
      L"sorry, you have been blocked",
      L"you are unable to access",
      L"error 1020",
  };
  const std::wstring lower = AsciiLower(text);
  for (const wchar_t* marker : kMarkers) {
    if (lower.find(marker) != std::wstring::npos) return true;
  }
  return false;
}

inline bool ContainsVideoTag(const std::wstring& html) {
  return AsciiLower(html).find(L"<video") != std::wstring::npos;
}

inline bool ParseJsonStringAt(const std::wstring& text, size_t* cursor,
                       std::wstring* out) {
  size_t i = *cursor;
  if (i >= text.size() || text[i] != L'"') return false;
  ++i;
  std::wstring value;
  while (i < text.size()) {
    const wchar_t c = text[i++];
    if (c == L'"') {
      *cursor = i;
      *out = std::move(value);
      return true;
    }
    if (c != L'\\') {
      value.push_back(c);
      continue;
    }
    if (i >= text.size()) return false;
    const wchar_t escape = text[i++];
    switch (escape) {
      case L'"':
      case L'\\':
      case L'/':
        value.push_back(escape);
        break;
      case L'b':
        value.push_back(L'\b');
        break;
      case L'f':
        value.push_back(L'\f');
        break;
      case L'n':
        value.push_back(L'\n');
        break;
      case L'r':
        value.push_back(L'\r');
        break;
      case L't':
        value.push_back(L'\t');
        break;
      case L'u': {
        if (i + 4 > text.size()) return false;
        unsigned code = 0;
        for (int n = 0; n < 4; ++n) {
          const wchar_t h = text[i++];
          code <<= 4;
          if (h >= L'0' && h <= L'9') {
            code |= static_cast<unsigned>(h - L'0');
          } else if (h >= L'a' && h <= L'f') {
            code |= static_cast<unsigned>(h - L'a' + 10);
          } else if (h >= L'A' && h <= L'F') {
            code |= static_cast<unsigned>(h - L'A' + 10);
          } else {
            return false;
          }
        }
        value.push_back(static_cast<wchar_t>(code));
        break;
      }
      default:
        value.push_back(escape);
        break;
    }
  }
  return false;
}

inline void SkipJsonWhitespace(const std::wstring& text, size_t* cursor) {
  while (*cursor < text.size()) {
    const wchar_t c = text[(*cursor)];
    if (c != L' ' && c != L'\n' && c != L'\r' && c != L'\t') break;
    ++(*cursor);
  }
}

inline bool ParseJsonStringArray(const std::wstring& json,
                          std::vector<std::wstring>* out,
                          size_t* cursor = nullptr) {
  size_t i = cursor ? *cursor : 0;
  auto done = [&]() {
    if (cursor) *cursor = i + 1;
    return true;
  };
  SkipJsonWhitespace(json, &i);
  if (i >= json.size() || json[i] != L'[') return false;
  ++i;
  while (i < json.size()) {
    SkipJsonWhitespace(json, &i);
    if (i < json.size() && json[i] == L']') return done();
    std::wstring value;
    if (!ParseJsonStringAt(json, &i, &value)) return false;
    out->push_back(std::move(value));
    SkipJsonWhitespace(json, &i);
    if (i < json.size() && json[i] == L',') {
      ++i;
      continue;
    }
    if (i < json.size() && json[i] == L']') return done();
    return false;
  }
  return false;
}

// Read only the fixed schema emitted by kMediaScript. A URL containing
// escaped JSON punctuation must never change which list it belongs to.
inline bool ParseMediaResult(const std::wstring& json,
                             std::vector<std::wstring>* media,
                             std::vector<std::wstring>* frames,
                             std::wstring* playback,
                             std::vector<std::wstring>* video,
                             std::wstring* playing,
                             std::vector<std::wstring>* short_urls) {
  size_t i = 0;
  auto take = [&](wchar_t c) {
    SkipJsonWhitespace(json, &i);
    return i < json.size() && json[i++] == c;
  };
  if (!take(L'{')) return false;
  unsigned seen = 0;
  do {
    SkipJsonWhitespace(json, &i);
    std::wstring field;
    if (!ParseJsonStringAt(json, &i, &field) || !take(L':')) return false;
    SkipJsonWhitespace(json, &i);
    if (field == L"mediaUrls" && !(seen & 1)) {
      if (!ParseJsonStringArray(json, media, &i) || media->size() > 64) return false;
      seen |= 1;
    } else if (field == L"iframeUrls" && !(seen & 2)) {
      if (!ParseJsonStringArray(json, frames, &i) || frames->size() > 16) return false;
      seen |= 2;
    } else if (field == L"playback" && !(seen & 4)) {
      if (!ParseJsonStringAt(json, &i, playback)) return false;
      seen |= 4;
    } else if (field == L"playing" && !(seen & 16)) {
      if (!ParseJsonStringAt(json, &i, playing) || playing->size() > 4096) return false;
      seen |= 16;
    } else if (field == L"short" && !(seen & 32)) {
      if (!ParseJsonStringArray(json, short_urls, &i) || short_urls->size() > 16) return false;
      seen |= 32;
    } else if (field == L"video" && !(seen & 8)) {
      if (!ParseJsonStringArray(json, video, &i) || video->size() != 5) return false;
      for (const auto& value : *video) {
        if (value.empty() || value.size() > 6 ||
            value.find_first_not_of(L"0123456789") != std::wstring::npos) return false;
      }
      seen |= 8;
    } else {
      return false;
    }
    SkipJsonWhitespace(json, &i);
    if (i >= json.size() || json[i] != L',') break;
    ++i;
  } while (true);
  return take(L'}') && seen == 63;
}

inline bool ParseJsonStringLiteral(const std::wstring& json, std::wstring* out) {
  size_t i = 0;
  SkipJsonWhitespace(json, &i);
  return ParseJsonStringAt(json, &i, out);
}

}  // namespace vela_sniffer

#endif  // RUNNER_WEBVIEW_SNIFFER_SCRIPTS_H_
