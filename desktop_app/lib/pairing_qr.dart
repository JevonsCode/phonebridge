import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'design.dart';

/// Only a change in the PNG contents should interrupt a scan.
class PairingQr extends StatefulWidget {
  const PairingQr({
    super.key,
    required this.bytes,
    required this.size,
    required this.zh,
    this.issuedAt,
    this.expiresAt,
  });
  final Uint8List bytes;
  final double size;
  final bool zh;
  // Optional absolute timestamps in Unix milliseconds. Static codes have neither.
  final int? issuedAt, expiresAt;

  @override
  State<PairingQr> createState() => _PairingQrState();
}

class _PairingQrState extends State<PairingQr>
    with SingleTickerProviderStateMixin {
  late Uint8List _bytes = widget.bytes;
  late final _fade = AnimationController(
    vsync: this,
    value: 1,
    duration: const Duration(milliseconds: 180),
  );
  late final _opacity = _fade.drive(CurveTween(curve: Curves.easeOut));
  Timer? _tick;
  int? _remainingMs;

  @override
  void initState() {
    super.initState();
    _syncDeadline();
  }

  @override
  void didUpdateWidget(PairingQr oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(_bytes, widget.bytes)) {
      _bytes = widget.bytes;
      // Never overlay codes from two different rooms.
      if (MediaQuery.disableAnimationsOf(context)) {
        _fade.value = 1;
      } else {
        _fade.forward(from: 0);
      }
    }
    if (widget.expiresAt != oldWidget.expiresAt ||
        widget.issuedAt != oldWidget.issuedAt) {
      _syncDeadline();
    }
  }

  void _syncDeadline() {
    _tick?.cancel();
    final end = widget.expiresAt;
    if (end == null) {
      _remainingMs = null;
      return;
    }
    final remaining = end - DateTime.now().millisecondsSinceEpoch;
    _remainingMs = remaining;
    if (remaining > 0) {
      // Recheck wall time instead of decrementing a counter when the Mac sleeps.
      _tick = Timer(
        Duration(milliseconds: (remaining - 1) % 1000 + 1),
        () => setState(_syncDeadline),
      );
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final left = _remainingMs;
    final start = widget.issuedAt;
    final end = widget.expiresAt;
    final size = widget.size;
    if (left != null && left <= 0) {
      return SizedBox.square(
        dimension: size,
        child: Center(
          child: Text(widget.zh ? '配对码已过期' : 'Pairing code expired'),
        ),
      );
    }
    return SizedBox(
      width: size,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          RepaintBoundary(
            child: ColoredBox(
              color: Colors.white,
              child: FadeTransition(
                key: const Key('pairing-qr-fade'),
                opacity: _opacity,
                child: Image.memory(
                  _bytes,
                  width: size,
                  height: size,
                  filterQuality: FilterQuality.none,
                  semanticLabel: widget.zh
                      ? '手机配对二维码'
                      : 'Phone pairing QR code',
                  errorBuilder: (_, _, _) => SizedBox.square(
                    dimension: size,
                    child: const Icon(
                      Icons.qr_code_rounded,
                      size: 96,
                      color: muted,
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (left != null && end != null && start != null && end > start) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: (left / (end - start)).clamp(0.0, 1.0),
              minHeight: 3,
              borderRadius: BorderRadius.circular(2),
              semanticsLabel: widget.zh
                  ? '配对码剩余有效期'
                  : 'Pairing code time remaining',
            ),
            const SizedBox(height: 4),
            Text(
              widget.zh
                  ? '剩余 ${(left / 1000).ceil()} 秒'
                  : '${(left / 1000).ceil()}s remaining',
              style: const TextStyle(color: muted, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}
