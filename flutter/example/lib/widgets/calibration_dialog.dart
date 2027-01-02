import 'package:flutter/material.dart';
import 'package:cambrian_ios_camera/cambrian_ios_camera.dart';

/// Modal dialog for clearing the calibrations. White and black are calibrated by
/// tapping and long-pressing the preview.
class CalibrationDialog extends StatefulWidget {
  final CameraEngine engine;
  const CalibrationDialog({super.key, required this.engine});

  static Future<void> show(BuildContext context, CameraEngine engine) =>
      showDialog(
          context: context, builder: (_) => CalibrationDialog(engine: engine));

  @override
  State<CalibrationDialog> createState() => _CalibrationDialogState();
}

class _CalibrationDialogState extends State<CalibrationDialog> {
  String? _message;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action, String done) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
      if (mounted) setState(() => _message = done);
    } on CameraException catch (e) {
      if (mounted) setState(() => _message = 'Failed: ${e.message}');
    } finally {
      // Always clear _busy, even if the call threw — otherwise the spinner
      // hangs and the buttons stay disabled forever.
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Calibration'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Tap a white area of the preview to calibrate white.\n'
              'Long-press a black area to calibrate black.'),
          if (_busy) const CircularProgressIndicator(),
          if (!_busy && _message != null) Text(_message!),
          const SizedBox(height: 16),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(widget.engine.clearBlackBalance,
                        'Black balance cleared.'),
                child: const Text('Clear black balance')),
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(widget.engine.clearBlackLevel,
                        'Black level cleared.'),
                child: const Text('Clear black level')),
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(widget.engine.clearWhiteBalance,
                        'White balance cleared.'),
                child: const Text('Clear balance')),
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(widget.engine.clearWhiteLevel,
                        'White level cleared.'),
                child: const Text('Clear level')),
          ]),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'))
        ],
      );
}
