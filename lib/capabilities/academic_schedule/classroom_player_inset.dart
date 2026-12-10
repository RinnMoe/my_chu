import 'dart:math' as math;

import 'package:flutter/material.dart';

class ClassroomInsetGeometry {
  Rect? rect;
}

/// A bounded, movable 16:9 picture with four independently draggable corners.
class ClassroomPlayerInset extends StatefulWidget {
  const ClassroomPlayerInset({
    super.key,
    required this.bounds,
    required this.geometry,
    required this.child,
    required this.onInteractionStart,
    required this.onInteractionEnd,
  });
  final Rect bounds;
  final ClassroomInsetGeometry geometry;
  final Widget child;
  final VoidCallback onInteractionStart, onInteractionEnd;
  @override
  State<ClassroomPlayerInset> createState() => _ClassroomPlayerInsetState();
}

class _ClassroomPlayerInsetState extends State<ClassroomPlayerInset> {
  static const _aspect = 16 / 9;
  Rect? _resizeStart;
  Offset? _pointerStart;

  Rect _fit(Rect rect) {
    final bounds = widget.bounds;
    final maxWidth = math.max(
      0.0,
      math.min(bounds.width, bounds.height * _aspect),
    );
    final width =
        rect.width.clamp(math.min(120.0, maxWidth), maxWidth).toDouble();
    final height = width / _aspect;
    return Rect.fromLTWH(
      rect.left.clamp(bounds.left, bounds.right - width),
      rect.top.clamp(bounds.top, bounds.bottom - height),
      width,
      height,
    );
  }

  Rect get _current {
    final bounds = widget.bounds;
    final width = math.min(bounds.width * .3, 260.0);
    return _fit(
      widget.geometry.rect ??
          Rect.fromLTWH(
            bounds.right - width,
            bounds.top,
            width,
            width / _aspect,
          ),
    );
  }

  void _resize(Offset pointer, bool left, bool top) {
    final start = _resizeStart!;
    final delta = pointer - _pointerStart!;
    final sx = left ? -1 : 1;
    final sy = top ? -1 : 1;
    final anchor = Offset(
      left ? start.right : start.left,
      top ? start.bottom : start.top,
    );
    final maxWidth = math.max(
      0.0,
      math.min(
        left ? anchor.dx - widget.bounds.left : widget.bounds.right - anchor.dx,
        (top
                ? anchor.dy - widget.bounds.top
                : widget.bounds.bottom - anchor.dy) *
            _aspect,
      ),
    );
    final change =
        (sx * delta.dx + sy * delta.dy / _aspect) /
        (1 + 1 / (_aspect * _aspect));
    final width =
        (start.width + change)
            .clamp(math.min(120.0, maxWidth), maxWidth)
            .toDouble();
    final height = width / _aspect;
    setState(
      () =>
          widget.geometry.rect = Rect.fromLTWH(
            left ? anchor.dx - width : anchor.dx,
            top ? anchor.dy - height : anchor.dy,
            width,
            height,
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rect = _current;
    final cornerSize = (rect.height * 0.35).clamp(20.0, 32.0);
    return Positioned.fromRect(
      rect: rect,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => widget.onInteractionStart(),
        onPanUpdate:
            (details) => setState(
              () => widget.geometry.rect = _fit(_current.shift(details.delta)),
            ),
        onPanEnd: (_) => widget.onInteractionEnd(),
        onPanCancel: widget.onInteractionEnd,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: widget.child,
            ),
            for (final left in [true, false])
              for (final top in [true, false])
                Positioned(
                  left: left ? 0 : null,
                  right: left ? null : 0,
                  top: top ? 0 : null,
                  bottom: top ? null : 0,
                  child: Semantics(
                    label: '缩放${left ? '左' : '右'}${top ? '上' : '下'}角',
                    child: GestureDetector(
                      key: ValueKey(
                        'inset-resize-${top ? 'top' : 'bottom'}-${left ? 'left' : 'right'}',
                      ),
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (details) {
                        _resizeStart = _current;
                        _pointerStart = details.globalPosition;
                        widget.onInteractionStart();
                      },
                      onPanUpdate:
                          (details) =>
                              _resize(details.globalPosition, left, top),
                      onPanEnd: (_) => widget.onInteractionEnd(),
                      onPanCancel: widget.onInteractionEnd,
                      child: SizedBox(
                        width: cornerSize,
                        height: cornerSize,
                        child: Align(
                          alignment: Alignment(left ? -1 : 1, top ? -1 : 1),
                          child: Container(
                            width: 12,
                            height: 12,
                            margin: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              border: Border(
                                top:
                                    top
                                        ? const BorderSide(
                                          color: Colors.white70,
                                          width: 2,
                                        )
                                        : BorderSide.none,
                                bottom:
                                    !top
                                        ? const BorderSide(
                                          color: Colors.white70,
                                          width: 2,
                                        )
                                        : BorderSide.none,
                                left:
                                    left
                                        ? const BorderSide(
                                          color: Colors.white70,
                                          width: 2,
                                        )
                                        : BorderSide.none,
                                right:
                                    !left
                                        ? const BorderSide(
                                          color: Colors.white70,
                                          width: 2,
                                        )
                                        : BorderSide.none,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}
