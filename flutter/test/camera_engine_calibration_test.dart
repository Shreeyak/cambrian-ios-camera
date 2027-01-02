import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:cambrian_ios_camera/cambrian_ios_camera.dart';
import 'package:cambrian_ios_camera/testing.dart';
import 'package:cambrian_ios_camera/src/pigeon/cambrian_ios_camera_api.g.dart'
    as g;
import 'mocks/mocks.mocks.dart';

g.WhiteCalibrationResult _fakeResult() => g.WhiteCalibrationResult(
      refusal: g.WhiteCalibrationRefusal(
        code: g.WhiteRefusalCode.tooDark,
        message: 'The patch is too dark.',
        advice: 'Add light.',
      ),
    );

void main() {
  late MockCameraEngineHostApi api;
  late CameraEngine engine;
  setUp(() {
    api = MockCameraEngineHostApi();
    engine = CameraEngineTesting.create(api: api);
  });

  test('calibrateWhitePatch passes the point and returns the result', () async {
    final r = _fakeResult();
    when(api.calibrateWhitePatch(any, any)).thenAnswer((_) async => r);
    expect(await engine.calibrateWhitePatch(x: 0.25, y: 0.75), r);
    verify(api.calibrateWhitePatch(0.25, 0.75)).called(1);
  });
  test('calibration toggles forward to the host api', () async {
    when(api.enableWhiteBalance()).thenAnswer((_) async {});
    when(api.disableWhiteBalance()).thenAnswer((_) async {});
    when(api.enableWhitePoint()).thenAnswer((_) async {});
    when(api.disableWhitePoint()).thenAnswer((_) async {});
    when(api.clearWhiteBalance()).thenAnswer((_) async {});
    when(api.enableBlackPoint()).thenAnswer((_) async {});
    when(api.disableBlackPoint()).thenAnswer((_) async {});
    when(api.clearBlackPoint()).thenAnswer((_) async {});
    when(api.clearWhiteLevel()).thenAnswer((_) async {});
    await engine.clearWhiteLevel();
    verify(api.clearWhiteLevel()).called(1);
    await engine.enableWhiteBalance();
    await engine.disableWhiteBalance();
    await engine.enableWhitePoint();
    await engine.disableWhitePoint();
    await engine.clearWhiteBalance();
    await engine.enableBlackPoint();
    await engine.disableBlackPoint();
    await engine.clearBlackPoint();
    verify(api.enableWhiteBalance()).called(1);
    verify(api.disableWhiteBalance()).called(1);
    verify(api.enableWhitePoint()).called(1);
    verify(api.disableWhitePoint()).called(1);
    verify(api.clearWhiteBalance()).called(1);
    verify(api.enableBlackPoint()).called(1);
    verify(api.disableBlackPoint()).called(1);
    verify(api.clearBlackPoint()).called(1);
  });
  test('enableWhitePoint surfaces not-calibrated as invalidState', () async {
    when(api.enableWhitePoint()).thenThrow(
      PlatformException(
        code: 'invalidState',
        message: 'White balance has not been calibrated.',
      ),
    );
    await expectLater(
      engine.enableWhitePoint(),
      throwsA(
        isA<CameraException>()
            .having((e) => e.code, 'code', CameraErrorCode.invalidState),
      ),
    );
  });
  test('calibrateBlackPatch passes the point and returns the result', () async {
    final r = g.BlackCalibrationResult(
      refusal: g.BlackCalibrationRefusal(
        code: g.BlackRefusalCode.tooBright,
        message: 'The patch is too bright.',
        advice: 'Cover the light, or choose a dark spot.',
      ),
    );
    when(api.calibrateBlackPatch(any, any)).thenAnswer((_) async => r);
    expect(await engine.calibrateBlackPatch(x: 0.25, y: 0.75), r);
    verify(api.calibrateBlackPatch(0.25, 0.75)).called(1);
  });
  test('black clears forward to the host api', () async {
    when(api.clearBlackBalance()).thenAnswer((_) async {});
    when(api.clearBlackLevel()).thenAnswer((_) async {});
    await engine.clearBlackBalance();
    await engine.clearBlackLevel();
    verify(api.clearBlackBalance()).called(1);
    verify(api.clearBlackLevel()).called(1);
  });
}
