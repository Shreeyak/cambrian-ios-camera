// Pigeon DSL for cambrian_ios_camera.
//
// Regenerate with:
//   cd flutter && dart run pigeon --input pigeons/cambrian_ios_camera_api.dart
//
// Output locations:
//   - Dart:   lib/src/pigeon/cambrian_ios_camera_api.g.dart
//   - Swift:  ios/cambrian_ios_camera/Sources/cambrian_ios_camera/Pigeon/cambrian_ios_camera_api.g.swift
//   - Kotlin: android/src/main/kotlin/com/cambrian/cambrian_ios_camera/cambrian_ios_camera_api.g.kt
//
// All generated files are committed to git for review on bumps.

import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/src/pigeon/cambrian_ios_camera_api.g.dart',
    dartOptions: DartOptions(),
    swiftOut: 'ios/cambrian_ios_camera/Sources/cambrian_ios_camera/Pigeon/cambrian_ios_camera_api.g.swift',
    swiftOptions: SwiftOptions(),
    kotlinOut: 'android/src/main/kotlin/com/cambrian/cambrian_ios_camera/cambrian_ios_camera_api.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.cambrian.cambrian_ios_camera'),
    dartPackageName: 'cambrian_ios_camera',
  ),
)
// ─── ENUMS ──────────────────────────────────────────────────────────────────

enum SessionState {
  opening,
  streaming,
  recovering,
  paused,
  error,
  closed,
  interrupted,
}

// Mirrors CameraKit `StreamId` (frame-delivery-rework): `.natural` was dropped
// and `processed` renamed to `primary`.
enum StreamId { primary, tracker }

enum CameraPermissionStatus { notDetermined, denied, restricted, authorized }

enum PhotosDestination { none, copy, move }

// Mirrors CameraKit `CameraMode` exactly (Capabilities.swift:127). The Pigeon
// enum must not declare cases the Swift target lacks — the adapter mapper
// would have no destination to map them to.
enum CameraMode { auto, manual }

// Mirrors CameraKit `WhiteBalanceMode` exactly (Capabilities.swift:132).
enum WhiteBalanceMode { auto, locked, manual }

enum RecordingStateKind { idle, recording, finalizing }

enum CameraErrorCode {
  cameraNotFound,
  cameraInUse,
  permissionDenied,
  cameraAccessError,
  cameraDisconnected,
  configurationFailed,
  captureFailure,
  recordingStartFailed,
  recordingFailed,
  recordingTruncated,
  frameStall,
  maxRetriesExceeded,
  unknownError,
  settingsConflict,
  invalidFormat,
  fpsDegraded,
  aeConvergenceTimeout,
  invalidState,
  hardwareError,
  notOpen, // Adapter-injected — represents EngineError.notOpen, not an ErrorCode.
}

// ─── VALUE TYPES ────────────────────────────────────────────────────────────

class PSize {
  PSize(this.width, this.height);
  final int width;
  final int height;
}

class PRect {
  PRect(this.x, this.y, this.width, this.height);
  final int x;
  final int y;
  final int width;
  final int height;
}

class OpenConfiguration {
  OpenConfiguration({
    this.cameraId,
    this.captureResolution,
    this.targetFps,
    this.cropRegion,
    this.initialSettings,
  });
  String? cameraId;
  PSize? captureResolution;

  /// Target capture frame rate, locked in every mode. `null` → the default (30).
  ///
  /// Validated at open against the selected resolution's supported ranges
  /// (see [SessionCapabilities.supportedFrameRates]); an unsupported
  /// `(captureResolution, targetFps)` pair fails the open with a configuration error.
  int? targetFps;
  PRect? cropRegion;
  CameraSettings? initialSettings;
}

/// A capture resolution paired with a frame-rate range it supports.
///
/// One entry per (size, supported range); a size can appear more than once (e.g. a
/// full-FOV 1–60 range and a binned 2–240 slow-mo range). Mirror of CameraKit
/// `FrameRateRange`.
class PFrameRateRange {
  PFrameRateRange(this.size, this.minFps, this.maxFps);
  final PSize size;
  final int minFps;
  final int maxFps;
}

// Pigeon-flattened mirror of CameraKit `SessionCapabilities`. Min/Max pairs
// replace `ClosedRange<…>` (Pigeon has no Range type). Float ranges
// (`isoRange`, `evCompensationRange`) widen losslessly to `double` here.
class SessionCapabilities {
  SessionCapabilities({
    required this.supportedSizes,
    required this.supportedFrameRates,
    required this.activeFrameRate,
    required this.activeCaptureResolution,
    required this.activeCropRegion,
    required this.streamPixelFormat,
    required this.isoMin,
    required this.isoMax,
    required this.exposureDurationMinNs,
    required this.exposureDurationMaxNs,
    required this.focusMin,
    required this.focusMax,
    required this.zoomMin,
    required this.zoomMax,
    required this.evMin,
    required this.evMax,
  });
  List<PSize?> supportedSizes;

  /// Frame-rate ranges supported per resolution (live device data, incl. slow-mo).
  /// A caller reads this to pick a valid `(captureResolution, targetFps)`.
  List<PFrameRateRange?> supportedFrameRates;

  /// The frame rate the session is locked to (the resolved [OpenConfiguration.targetFps]).
  int activeFrameRate;
  PSize activeCaptureResolution;
  PRect activeCropRegion;
  String streamPixelFormat;
  double isoMin;
  double isoMax;
  int exposureDurationMinNs;
  int exposureDurationMaxNs;
  double focusMin;
  double focusMax;
  double zoomMin;
  double zoomMax;
  double evMin;
  double evMax;
}

class CameraSettings {
  CameraSettings({
    this.isoMode,
    this.iso,
    this.exposureMode,
    this.exposureTimeNs,
    this.focusMode,
    this.focusDistance,
    this.wbMode,
    this.wbGainR,
    this.wbGainG,
    this.wbGainB,
    this.zoomRatio,
    this.evCompensation,
  });
  CameraMode? isoMode;
  int? iso;
  CameraMode? exposureMode;
  int? exposureTimeNs;
  CameraMode? focusMode;
  double? focusDistance;
  WhiteBalanceMode? wbMode;
  double? wbGainR;
  double? wbGainG;
  double? wbGainB;
  double? zoomRatio;
  int? evCompensation;
}

class ProcessingParameters {
  ProcessingParameters({
    required this.brightness,
    required this.contrast,
    required this.saturation,
    required this.gamma,
  });
  double brightness;
  double contrast;
  double saturation;
  double gamma;
}

class StreamConfiguration {
  StreamConfiguration({
    required this.activeCaptureResolution,
    required this.activeCropRegion,
  });
  PSize activeCaptureResolution;
  PRect activeCropRegion;
}

class FrameResult {
  FrameResult({
    this.iso,
    this.exposureTimeNs,
    this.focusDistance,
    this.wbGainR,
    this.wbGainG,
    this.wbGainB,
  });
  int? iso;
  int? exposureTimeNs;
  double? focusDistance;
  double? wbGainR;
  double? wbGainG;
  double? wbGainB;
}

class RecordingOptions {
  RecordingOptions({
    this.bitrateBps,
    this.fps,
    this.outputPath,
    required this.photosDestination,
  });
  int? bitrateBps;

  /// Advisory writer frame rate. The *capture* rate is locked to
  /// [OpenConfiguration.targetFps] in every mode (configurable-frame-rate), so a
  /// value here that differs from the session's target does not change the delivered
  /// frame rate; leave it null to track the session frame rate.
  int? fps;
  String? outputPath;
  PhotosDestination photosDestination;
}

class RecordingStart {
  RecordingStart({required this.uri, required this.displayName});
  String uri;
  String displayName;
}

// Discriminated mirror of CameraKit `RecordingState` (idle has an associated
// `lastUri: String?`; recording/finalizing carry no payload).
class RecordingStateValue {
  RecordingStateValue({required this.kind, this.lastUri});
  RecordingStateKind kind;
  String? lastUri;
}

class RgbSample {
  RgbSample({required this.r, required this.g, required this.b});
  double r;
  double g;
  double b;
}

enum WhiteRefusalCode {
  tooBright,
  tooDark,
  noClearPeak,
  coloured,
  noNewPicture,
}

/// The values that one patch gave, and where it was, in output pixels.
class WhiteCalibration {
  WhiteCalibration({
    required this.gainR,
    required this.gainG,
    required this.gainB,
    required this.chroma,
    required this.level,
    required this.spot,
    required this.peak,
    required this.gainChanges,
    required this.patch,
  });
  double gainR;
  double gainG;
  double gainB;
  RgbSample chroma;
  double level;
  RgbSample spot;
  double peak;
  int gainChanges;
  PRect patch;
}

/// Why a white calibration changed nothing, in words for the operator.
class WhiteCalibrationRefusal {
  WhiteCalibrationRefusal({
    required this.code,
    required this.message,
    required this.advice,
  });
  WhiteRefusalCode code;
  String message;
  String advice;
}

/// Exactly one of the two is set.
class WhiteCalibrationResult {
  WhiteCalibrationResult({this.calibration, this.refusal});
  WhiteCalibration? calibration;
  WhiteCalibrationRefusal? refusal;
}

enum BlackRefusalCode {
  tooBright,
  coloured,
  noNewPicture,
}

/// The black that one patch gave, in camera values from 0 to 1, the white
/// factors worked out again for it, and where the patch was, in output pixels.
class BlackCalibration {
  BlackCalibration({
    required this.black,
    required this.peak,
    required this.whiteChroma,
    required this.whiteLevel,
    required this.patch,
  });
  RgbSample black;
  double peak;
  RgbSample whiteChroma;
  double whiteLevel;
  PRect patch;
}

/// Why a black calibration changed nothing, in words for the operator.
class BlackCalibrationRefusal {
  BlackCalibrationRefusal({
    required this.code,
    required this.message,
    required this.advice,
  });
  BlackRefusalCode code;
  String message;
  String advice;
}

/// Exactly one of the two is set.
class BlackCalibrationResult {
  BlackCalibrationResult({this.calibration, this.refusal});
  BlackCalibration? calibration;
  BlackCalibrationRefusal? refusal;
}

/// The calibration values that are stored now. The black values are in linear
/// light. The `is…Set` fields say which of them are set: a calibration can
/// measure a black of 0 and white factors of 1.
class CalibrationValues {
  CalibrationValues({
    required this.blackLevel,
    required this.blackBalance,
    required this.whiteChroma,
    required this.whiteLevel,
    required this.isBlackLevelSet,
    required this.isBlackBalanceSet,
    required this.isWhiteBalanceSet,
    required this.isWhiteLevelSet,
  });
  double blackLevel;
  RgbSample blackBalance;
  RgbSample whiteChroma;
  double whiteLevel;
  bool isBlackLevelSet;
  bool isBlackBalanceSet;
  bool isWhiteBalanceSet;
  bool isWhiteLevelSet;
}

class CameraError {
  CameraError({required this.code, required this.message, required this.isFatal});
  CameraErrorCode code;
  String message;
  bool isFatal;
}

// ─── HOST APIS ──────────────────────────────────────────────────────────────

@HostApi()
abstract class CameraEngineHostApi {
  // Lifecycle
  @async
  SessionCapabilities open(OpenConfiguration? configuration);
  @async
  void close();

  // Snapshots
  // Fresh read of the engine's ACTUAL current session state (not a replay of a
  // past stream event). A late observer reads this on subscribe to learn the
  // true current state, then observes streamState() for live transitions.
  @async
  SessionState currentState();
  @async
  CameraSettings? currentSettings();
  @async
  ProcessingParameters? currentProcessingParameters();
  @async
  bool isGlobalToneMappingOn();

  // Control
  @async
  void updateSettings(CameraSettings settings);
  @async
  void setResolution(PSize size);
  @async
  void setProcessingParams(ProcessingParameters params);
  @async
  void setCropRegion(PRect rect);

  // Capture
  @async
  String captureImage(String? outputPath, PhotosDestination photosDestination);
  @async
  String captureNaturalPicture(String? outputPath, PhotosDestination photosDestination);

  // Recording (no pause/resume — CameraKit has no recording-pause API)
  @async
  RecordingStart startRecording(RecordingOptions options);
  @async
  String stopRecording();

  // Calibration
  //
  // calibrateWhitePatch measures white balance and white level from the patch
  // centred on (x, y), fractions of the delivered frame. A refusal is a result,
  // not an error, and changes nothing.
  @async
  WhiteCalibrationResult calibrateWhitePatch(double x, double y);

  // calibrateBlackPatch measures black level and black balance from the same
  // kind of patch, on a spot that should be black.
  @async
  BlackCalibrationResult calibrateBlackPatch(double x, double y);
  @async
  CalibrationValues? calibrationValues();

  // Calibration toggles — flip the stored coefficients on/off without resampling.
  // enable* throw CameraErrorCode.invalidState when the matching calibration has
  // not run. White balance and white level are switched and cleared separately.
  // clear* discard the stored coefficients (a re-calibrate is then required).
  @async
  void enableWhiteBalance();
  @async
  void disableWhiteBalance();
  @async
  void enableWhitePoint();
  @async
  void disableWhitePoint();
  @async
  void clearWhiteBalance();
  @async
  void clearWhiteLevel();
  @async
  void enableBlackPoint();
  @async
  void disableBlackPoint();
  @async
  void clearBlackPoint();
  @async
  void clearBlackBalance();
  @async
  void clearBlackLevel();

  // Texture bridge
  @async
  int createPreviewTexture(StreamId stream);
  @async
  void destroyPreviewTexture(int textureId);
}

@HostApi()
abstract class PermissionsHostApi {
  @async
  CameraPermissionStatus cameraPermissionStatus();
  @async
  CameraPermissionStatus requestCameraPermission();
}

// ─── EVENT CHANNEL API ──────────────────────────────────────────────────────
//
// One @EventChannelApi with five methods. Functionally equivalent to five
// separate @EventChannelApi declarations: Pigeon still emits five distinct
// Stream<T> getters on Dart and five distinct *StreamHandler classes on
// Swift. Consolidating works around a Pigeon 22.x bug where the support
// classes (PigeonEventChannelWrapper / PigeonEventSink / PigeonStreamHandler)
// are emitted once *per* @EventChannelApi declaration, producing duplicate
// top-level class declarations that fail Swift compilation
// ("Invalid redeclaration of 'PigeonEventChannelWrapper'"). Fixed in
// Pigeon 23.x; revisit on bump.
//
// Each Stream<T> on the Dart side is fed by the matching
// CameraEngine.<X>Stream() AsyncStream<T> in the adapter via a per-stream
// bridging Task.

@EventChannelApi()
abstract class CameraEventApi {
  SessionState streamState();
  CameraError streamErrors();
  StreamConfiguration streamStreamConfigurations();
  FrameResult streamFrameResults();
  RecordingStateValue streamRecordingStates();
}
