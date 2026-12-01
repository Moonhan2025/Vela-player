import 'package:meta/meta.dart';

/// Confidence level of an [EnhancementComponent] digest declaration.
///
/// [verified] is only allowed when [EnhancementComponent.sha256] is a real
/// 64-character hexadecimal digest and [EnhancementComponent.sizeBytes] is a
/// positive byte count obtained from a reviewable upstream source. When the
/// value cannot be verified it must be downgraded to [unresolved] instead of
/// being guessed.
enum EnhancementDigestStatus { verified, unresolved }

/// Metadata-only description of one piece of the official AnimeJaNai
/// enhancement runtime.
///
/// No binary, model, checksum file or download archive is carried by this
/// repository: this record only points at the reviewable upstream release.
@immutable
class EnhancementComponent {
  const EnhancementComponent({
    required this.id,
    required this.fileName,
    required this.bundleVersion,
    required this.componentVersion,
    required this.sizeBytes,
    required this.sha256,
    required this.digestStatus,
    required this.license,
    required this.metadataUrl,
    required this.contentsNote,
  });

  final String id;
  final String fileName;

  /// Upstream bundle version this component belongs to; fixed to `3.12.5`.
  final String bundleVersion;

  /// Component version when it can be verified, otherwise an empty string.
  final String componentVersion;

  /// Archive size in bytes when it can be verified, otherwise `null`.
  final int? sizeBytes;

  /// Lowercase SHA-256 of the archive when verified, otherwise `null`.
  final String? sha256;

  final EnhancementDigestStatus digestStatus;

  /// License declaration; `unresolved` when it cannot be verified.
  final String license;

  /// Reviewable upstream release page for this component.
  final String metadataUrl;

  /// Human-readable description of what the archive contains.
  final String contentsNote;

  bool get isVerified => digestStatus == EnhancementDigestStatus.verified;

  bool get isUnresolved => digestStatus == EnhancementDigestStatus.unresolved;
}

/// Stable identifiers for the three official components.
abstract final class EnhancementComponentIds {
  static const String overlay = 'animejanai_overlay';
  static const String trtRuntime = 'trt_runtime_windows_x64';
  static const String rife = 'component_rife';
}

/// Official AnimeJaNai enhancement runtime manifest, locked to upstream
/// `3.12.5`.
///
/// The assets below were cross-checked against the public upstream release
/// metadata (2026-12-01):
/// - `mpv-upscale-2x_animejanai-overlay-3.12.5.7z` and `component-rife.7z`
///   are assets of `the-database/mpv-AnimeJaNai` tag `3.12.5`; their sizes and
///   SHA-256 values come from the GitHub release asset metadata.
/// - `3.12.5/manifest.json` (SHA-256 matches that release asset digest)
///   references the `runtime-2` pack index with `index_sha256`
///   `5b6f0450...aea1`; the fetched index matches that digest and declares
///   `trt-runtime-windows-x64.7z` with the size and SHA-256 used here.
@immutable
class EnhancementManifest {
  const EnhancementManifest({
    this.schemaVersion = currentSchemaVersion,
    required this.components,
  });

  static const int currentSchemaVersion = 1;
  static const String upstreamVersion = '3.12.5';

  static final EnhancementManifest official = EnhancementManifest(
    components: <EnhancementComponent>[
      const EnhancementComponent(
        id: EnhancementComponentIds.overlay,
        fileName: 'mpv-upscale-2x_animejanai-overlay-3.12.5.7z',
        bundleVersion: upstreamVersion,
        componentVersion: '3.12.5',
        sizeBytes: 97195077,
        sha256:
            '3196a71c3cad1821c26adc4d4f6c474c163e6099a6f3b8762522aba6dcbcbfe8',
        digestStatus: EnhancementDigestStatus.verified,
        license: 'GPL-2.0',
        metadataUrl:
            'https://github.com/the-database/mpv-AnimeJaNai/releases/tag/3.12.5',
        contentsNote:
            'AnimeJaNai 3.12.5 Windows overlay：aji 推理运行时、onnx 模型目录与配置模板（不含 TensorRT 运行时）',
      ),
      const EnhancementComponent(
        id: EnhancementComponentIds.trtRuntime,
        fileName: 'trt-runtime-windows-x64.7z',
        bundleVersion: upstreamVersion,
        componentVersion: '11.4.0.106-cuda13.4',
        sizeBytes: 167328448,
        sha256:
            'e90ecfce92ff35af48a595cb16003e4df7a3f77e812737d8e9d14a4a41722d95',
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl:
            'https://github.com/the-database/animejanai-inference/releases/tag/runtime-2',
        contentsNote:
            'TensorRT 11.4.0.106 / CUDA 13.4 运行时（nvinfer_11.dll、nvinfer_plugin_11.dll 等）',
      ),
      const EnhancementComponent(
        id: EnhancementComponentIds.rife,
        fileName: 'component-rife.7z',
        bundleVersion: upstreamVersion,
        componentVersion: '4.26',
        sizeBytes: 462444572,
        sha256:
            '6605c66e25286528854dbaa71b28b60ff67607d717ec10d4f253c90868e16d72',
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl:
            'https://github.com/the-database/mpv-AnimeJaNai/releases/tag/3.12.5',
        contentsNote: '仅 rife_v4.26.onnx',
      ),
    ],
  );

  final int schemaVersion;
  final List<EnhancementComponent> components;

  EnhancementComponent? componentById(String id) {
    for (final component in components) {
      if (component.id == id) {
        return component;
      }
    }
    return null;
  }

  List<EnhancementComponent> get unresolvedComponents => components
      .where((component) => component.isUnresolved)
      .toList(growable: false);
}

/// Read-only view of the locked upstream version.
///
/// The static constant and the instance field share the frozen name
/// `upstreamVersion`; Dart forbids declaring both on the same class, so the
/// instance side is exposed through this extension.
extension EnhancementManifestVersion on EnhancementManifest {
  String get upstreamVersion => EnhancementManifest.upstreamVersion;
}