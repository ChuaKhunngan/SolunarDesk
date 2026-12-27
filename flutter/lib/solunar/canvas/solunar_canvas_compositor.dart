// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 SolunarDesk Contributors (ChuaKhunngan/SolunarDesk)

import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/solunar/services/solunar_display_layout_manager.dart';

/// A single remote display placed freely on the global physical-pixel canvas
/// (Photoshop / OBS style). Higher [zIndex] occludes lower [zIndex].
class SolunarCanvasLayer {
  final int displayIndex;
  final Rect canvasRect;
  final int zIndex;

  const SolunarCanvasLayer({
    required this.displayIndex,
    required this.canvasRect,
    required this.zIndex,
  });

  SolunarCanvasLayer copyWith({
    int? displayIndex,
    Rect? canvasRect,
    int? zIndex,
  }) {
    return SolunarCanvasLayer(
      displayIndex: displayIndex ?? this.displayIndex,
      canvasRect: canvasRect ?? this.canvasRect,
      zIndex: zIndex ?? this.zIndex,
    );
  }

  Map<String, dynamic> toJson() => {
        'displayIndex': displayIndex,
        'left': canvasRect.left,
        'top': canvasRect.top,
        'width': canvasRect.width,
        'height': canvasRect.height,
        'zIndex': zIndex,
      };

  static SolunarCanvasLayer fromJson(Map<String, dynamic> m) {
    return SolunarCanvasLayer(
      displayIndex: (m['displayIndex'] as num).toInt(),
      canvasRect: Rect.fromLTWH(
        (m['left'] as num).toDouble(),
        (m['top'] as num).toDouble(),
        (m['width'] as num).toDouble(),
        (m['height'] as num).toDouble(),
      ),
      zIndex: (m['zIndex'] as num?)?.toInt() ?? 0,
    );
  }
}

/// A strictly non-overlapping, zero-overdraw visible quad compiled for one local
/// physical monitor. Every pixel on that monitor is drawn at most once.
class SolunarVisiblePiece {
  final int displayIndex;

  /// Normalized `[0..1]` destination rectangle inside the local monitor's
  /// fullscreen window.
  final Rect dstNorm;

  /// Normalized `[0..1]` source UV crop inside the remote display's texture.
  final Rect srcUv;

  const SolunarVisiblePiece({
    required this.displayIndex,
    required this.dstNorm,
    required this.srcUv,
  });

  Map<String, dynamic> toJson() => {
        'displayIndex': displayIndex,
        'dstL': dstNorm.left,
        'dstT': dstNorm.top,
        'dstW': dstNorm.width,
        'dstH': dstNorm.height,
        'uvL': srcUv.left,
        'uvT': srcUv.top,
        'uvW': srcUv.width,
        'uvH': srcUv.height,
      };

  static SolunarVisiblePiece fromJson(Map<String, dynamic> m) {
    return SolunarVisiblePiece(
      displayIndex: (m['displayIndex'] as num).toInt(),
      dstNorm: Rect.fromLTWH(
        (m['dstL'] as num).toDouble(),
        (m['dstT'] as num).toDouble(),
        (m['dstW'] as num).toDouble(),
        (m['dstH'] as num).toDouble(),
      ),
      srcUv: Rect.fromLTWH(
        (m['uvL'] as num).toDouble(),
        (m['uvT'] as num).toDouble(),
        (m['uvW'] as num).toDouble(),
        (m['uvH'] as num).toDouble(),
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SolunarVisiblePiece &&
          displayIndex == other.displayIndex &&
          (dstNorm.left - other.dstNorm.left).abs() < 1e-5 &&
          (dstNorm.top - other.dstNorm.top).abs() < 1e-5 &&
          (dstNorm.width - other.dstNorm.width).abs() < 1e-5 &&
          (dstNorm.height - other.dstNorm.height).abs() < 1e-5 &&
          (srcUv.left - other.srcUv.left).abs() < 1e-5 &&
          (srcUv.top - other.srcUv.top).abs() < 1e-5 &&
          (srcUv.width - other.srcUv.width).abs() < 1e-5 &&
          (srcUv.height - other.srcUv.height).abs() < 1e-5;

  @override
  int get hashCode => Object.hash(
        displayIndex,
        (dstNorm.left * 10000).round(),
        (dstNorm.top * 10000).round(),
        (dstNorm.width * 10000).round(),
        (dstNorm.height * 10000).round(),
        (srcUv.left * 10000).round(),
        (srcUv.top * 10000).round(),
        (srcUv.width * 10000).round(),
        (srcUv.height * 10000).round(),
      );
}

/// Pure-geometry compiler for the SolunarCanvas Physical-Wall Free-Layer Compositor.
///
/// All canvas coordinates live in **real-world millimeters (`mm`)** so mixed-DPI
/// monitors (e.g., 27" 4K + 27" 2K + 14" MacBook XDR) align seamlessly in physical
/// space while each monitor renders at its own native pixel resolution, Hz, and HDR.
class SolunarCanvasCompositor {
  /// Computes physical panel `(widthMm, heightMm)` for a given diagonal [inches]
  /// while preserving the monitor's exact pixel [aspectRatio].
  static Size physicalSizeForDiagonalInches(
    double inches,
    double aspectRatio,
  ) {
    final safeInches = inches.clamp(6.0, 120.0);
    final safeAspect = aspectRatio > 0.1 ? aspectRatio : (16.0 / 9.0);
    final diagMm = safeInches * 25.4;
    final hMm = diagMm / math.sqrt(safeAspect * safeAspect + 1.0);
    final wMm = hMm * safeAspect;
    return Size(wMm, hMm);
  }

  /// Computes diagonal size in inches from millimeter dimensions.
  static double diagonalInchesFromMm(double widthMm, double heightMm) {
    if (widthMm <= 0 || heightMm <= 0) return 0.0;
    return math.sqrt(widthMm * widthMm + heightMm * heightMm) / 25.4;
  }

  /// Returns the bounding box spanning all [rects] (useful for cross-screen span).
  static Rect unionOfRects(Iterable<Rect> rects) {
    final it = rects.iterator;
    if (!it.moveNext()) return const Rect.fromLTWH(0, 0, 527, 296);
    double minL = it.current.left;
    double minT = it.current.top;
    double maxR = it.current.right;
    double maxB = it.current.bottom;
    while (it.moveNext()) {
      final r = it.current;
      minL = math.min(minL, r.left);
      minT = math.min(minT, r.top);
      maxR = math.max(maxR, r.right);
      maxB = math.max(maxB, r.bottom);
    }
    return Rect.fromLTRB(minL, minT, maxR, maxB);
  }

  /// Enforces rigid non-overlapping collision among local physical monitors on the
  /// millimeter wall (monitors may have arbitrary bezel/desk gaps, never overlap).
  static Rect resolveNonOverlappingMonitorMove({
    required int movingIndex,
    required Rect candidate,
    required Map<int, Rect> allViewports,
  }) {
    Rect resolved = candidate;
    for (int pass = 0; pass < 4; pass++) {
      bool adjusted = false;
      for (final entry in allViewports.entries) {
        if (entry.key == movingIndex) continue;
        final other = entry.value;
        final inter = resolved.intersect(other);
        if (inter.width > 0.05 && inter.height > 0.05) {
          final pushLeft = other.left - resolved.right; // negative
          final pushRight = other.right - resolved.left; // positive
          final pushUp = other.top - resolved.bottom; // negative
          final pushDown = other.bottom - resolved.top; // positive
          double bestDx = 0;
          double bestDy = 0;
          double bestAbs = double.infinity;
          void consider(double dx, double dy) {
            final d = dx.abs() + dy.abs();
            if (d < bestAbs) {
              bestAbs = d;
              bestDx = dx;
              bestDy = dy;
            }
          }
          consider(pushLeft, 0);
          consider(pushRight, 0);
          consider(0, pushUp);
          consider(0, pushDown);
          resolved = resolved.shift(Offset(bestDx, bestDy));
          adjusted = true;
        }
      }
      if (!adjusted) break;
    }
    return resolved;
  }

  /// Builds the default **physical-millimeter (`mm`)** viewport map for all
  /// connected local monitors, preserving OS relative adjacency (left/right/up/down)
  /// using each monitor's real EDID physical width & height in millimeters.
  static Map<int, Rect> computePhysicalViewports(
      List<SolunarLocalScreen> screens) {
    if (screens.isEmpty) return {};
    final primary = screens.firstWhere(
      (s) => s.isPrimary,
      orElse: () => screens.first,
    );
    final placed = <int, Rect>{
      primary.index: Rect.fromLTWH(
        0,
        0,
        math.max(50.0, primary.widthMm),
        math.max(50.0, primary.heightMm),
      ),
    };
    final remaining = screens.where((s) => s.index != primary.index).toList();
    // Place monitors in increasing distance from primary's logical center so
    // chained 3+ monitor setups snap cleanly to their nearest already-placed neighbor.
    remaining.sort((a, b) {
      final da = (a.rect.center - primary.rect.center).distanceSquared;
      final db = (b.rect.center - primary.rect.center).distanceSquared;
      return da.compareTo(db);
    });

    final screenByIdx = {for (final s in screens) s.index: s};
    for (final s in remaining) {
      // Find nearest already-placed screen in OS logical space.
      int anchorIdx = primary.index;
      double bestDist = double.infinity;
      for (final pIdx in placed.keys) {
        final anchor = screenByIdx[pIdx]!;
        final d = (s.rect.center - anchor.rect.center).distanceSquared;
        if (d < bestDist) {
          bestDist = d;
          anchorIdx = pIdx;
        }
      }
      final anchorLogical = screenByIdx[anchorIdx]!.rect;
      final anchorPhys = placed[anchorIdx]!;
      final w = math.max(50.0, s.widthMm);
      final h = math.max(50.0, s.heightMm);

      final dx = s.rect.center.dx - anchorLogical.center.dx;
      final dy = s.rect.center.dy - anchorLogical.center.dy;
      final horizWeight = dx.abs() /
          math.max(1.0, (anchorLogical.width + s.rect.width) * 0.5);
      final vertWeight = dy.abs() /
          math.max(1.0, (anchorLogical.height + s.rect.height) * 0.5);

      double x;
      double y;
      if (horizWeight >= vertWeight) {
        x = dx >= 0 ? anchorPhys.right : anchorPhys.left - w;
        final fracY = anchorLogical.height > 0
            ? (s.rect.top - anchorLogical.top) / anchorLogical.height
            : 0.0;
        y = anchorPhys.top +
            (fracY * anchorPhys.height).clamp(-h * 0.5, anchorPhys.height - h * 0.5);
        // Snap bottom or top edge if within 15mm, otherwise center vertically.
        if ((y - anchorPhys.top).abs() < 15.0) {
          y = anchorPhys.top;
        } else if (((y + h) - anchorPhys.bottom).abs() < 15.0) {
          y = anchorPhys.bottom - h;
        } else {
          y = anchorPhys.top + (anchorPhys.height - h) * 0.5;
        }
      } else {
        y = dy >= 0 ? anchorPhys.bottom : anchorPhys.top - h;
        final fracX = anchorLogical.width > 0
            ? (s.rect.left - anchorLogical.left) / anchorLogical.width
            : 0.0;
        x = anchorPhys.left +
            (fracX * anchorPhys.width).clamp(-w * 0.5, anchorPhys.width - w * 0.5);
        if ((x - anchorPhys.left).abs() < 15.0) {
          x = anchorPhys.left;
        } else if (((x + w) - anchorPhys.right).abs() < 15.0) {
          x = anchorPhys.right - w;
        } else {
          x = anchorPhys.left + (anchorPhys.width - w) * 0.5;
        }
      }
      final candidate = Rect.fromLTWH(x, y, w, h);
      placed[s.index] = resolveNonOverlappingMonitorMove(
        movingIndex: s.index,
        candidate: candidate,
        allViewports: placed,
      );
    }
    return placed;
  }

  /// Subtracts [cut] from [subject], returning 0..4 strictly non-overlapping
  /// axis-aligned sub-rectangles whose union equals `subject \ cut`.
  static List<Rect> subtractRect(Rect subject, Rect cut) {
    final inter = subject.intersect(cut);
    if (inter.width <= 0.05 || inter.height <= 0.05) {
      return [subject];
    }
    final out = <Rect>[];
    // Top band
    if (inter.top > subject.top + 0.05) {
      out.add(Rect.fromLTRB(subject.left, subject.top, subject.right, inter.top));
    }
    // Bottom band
    if (inter.bottom < subject.bottom - 0.05) {
      out.add(Rect.fromLTRB(
          subject.left, inter.bottom, subject.right, subject.bottom));
    }
    // Left band (between inter.top and inter.bottom)
    if (inter.left > subject.left + 0.05) {
      out.add(Rect.fromLTRB(subject.left, inter.top, inter.left, inter.bottom));
    }
    // Right band (between inter.top and inter.bottom)
    if (inter.right < subject.right - 0.05) {
      out.add(
          Rect.fromLTRB(inter.right, inter.top, subject.right, inter.bottom));
    }
    return out;
  }

  /// Compiles a monitor's exact **zero-overdraw** visible pieces from a list of
  /// free layers. Higher [zIndex] layers claim pixels first; lower layers are
  /// geometrically culled so every pixel on the monitor is rendered at most once.
  static List<SolunarVisiblePiece> compileMonitorPieces(
    Rect monitorViewport,
    List<SolunarCanvasLayer> layers,
  ) {
    if (monitorViewport.width <= 0 ||
        monitorViewport.height <= 0 ||
        layers.isEmpty) {
      return const [];
    }
    final sortedTopDown = List<SolunarCanvasLayer>.from(layers)
      ..sort((a, b) => b.zIndex.compareTo(a.zIndex));

    final occluders = <Rect>[];
    final pieces = <SolunarVisiblePiece>[];

    for (final layer in sortedTopDown) {
      if (layer.canvasRect.width <= 0.05 || layer.canvasRect.height <= 0.05) continue;
      final clipped = layer.canvasRect.intersect(monitorViewport);
      if (clipped.width <= 0.05 || clipped.height <= 0.05) continue;

      List<Rect> visibleRegions = [clipped];
      for (final occ in occluders) {
        if (visibleRegions.isEmpty) break;
        final next = <Rect>[];
        for (final r in visibleRegions) {
          next.addAll(subtractRect(r, occ));
        }
        visibleRegions = next;
      }

      for (final r in visibleRegions) {
        if (r.width <= 0.05 || r.height <= 0.05) continue;
        final dstNorm = Rect.fromLTWH(
          ((r.left - monitorViewport.left) / monitorViewport.width)
              .clamp(0.0, 1.0),
          ((r.top - monitorViewport.top) / monitorViewport.height)
              .clamp(0.0, 1.0),
          (r.width / monitorViewport.width).clamp(0.0, 1.0),
          (r.height / monitorViewport.height).clamp(0.0, 1.0),
        );
        final srcUv = Rect.fromLTWH(
          ((r.left - layer.canvasRect.left) / layer.canvasRect.width)
              .clamp(0.0, 1.0),
          ((r.top - layer.canvasRect.top) / layer.canvasRect.height)
              .clamp(0.0, 1.0),
          (r.width / layer.canvasRect.width).clamp(0.0, 1.0),
          (r.height / layer.canvasRect.height).clamp(0.0, 1.0),
        );
        pieces.add(SolunarVisiblePiece(
          displayIndex: layer.displayIndex,
          dstNorm: dstNorm,
          srcUv: srcUv,
        ));
      }
      occluders.add(clipped);
    }

    return pieces;
  }

  /// Fits a remote display aspect ratio cleanly inside [targetRect] (letterboxed
  /// or pillarboxed inside [targetRect]).
  static Rect fitAspectInside(Rect targetRect, double aspectRatio) {
    if (aspectRatio <= 0 || targetRect.width <= 0 || targetRect.height <= 0) {
      return targetRect;
    }
    final targetAspect = targetRect.width / targetRect.height;
    if (aspectRatio >= targetAspect) {
      final h = targetRect.width / aspectRatio;
      final y = targetRect.top + (targetRect.height - h) * 0.5;
      return Rect.fromLTWH(targetRect.left, y, targetRect.width, h);
    } else {
      final w = targetRect.height * aspectRatio;
      final x = targetRect.left + (targetRect.width - w) * 0.5;
      return Rect.fromLTWH(x, targetRect.top, w, targetRect.height);
    }
  }

  /// Converts a legacy slot assignment `Map<localScreenIdx, List<remoteDisplayIdx>>`
  /// into an equivalent list of [SolunarCanvasLayer]s on [viewports].
  static List<SolunarCanvasLayer> layersFromAssignments({
    required Map<int, List<int>> assignments,
    required Map<int, Rect> viewports,
    required List<Display> remoteDisplays,
  }) {
    final layers = <SolunarCanvasLayer>[];
    int z = 0;
    for (final entry in assignments.entries) {
      final vp = viewports[entry.key];
      final list = entry.value;
      if (vp == null || list.isEmpty) continue;
      if (list.length == 1) {
        final dIdx = list.first;
        if (dIdx < 0 || dIdx >= remoteDisplays.length) continue;
        final d = remoteDisplays[dIdx];
        final aspect =
            (d.width > 0 && d.height > 0) ? d.width / d.height : 16 / 9;
        layers.add(SolunarCanvasLayer(
          displayIndex: dIdx,
          canvasRect: fitAspectInside(vp, aspect),
          zIndex: z++,
        ));
      } else {
        // Side-by-side proportional split inside this monitor viewport.
        double totalAspect = 0;
        final valid = <int>[];
        for (final dIdx in list) {
          if (dIdx >= 0 && dIdx < remoteDisplays.length) {
            final d = remoteDisplays[dIdx];
            totalAspect +=
                (d.width > 0 && d.height > 0) ? d.width / d.height : 16 / 9;
            valid.add(dIdx);
          }
        }
        if (valid.isEmpty || totalAspect <= 0) continue;
        final slotH = math.min(vp.height, vp.width / totalAspect);
        final totalW = slotH * totalAspect;
        double curX = vp.left + (vp.width - totalW) * 0.5;
        final topY = vp.top + (vp.height - slotH) * 0.5;
        for (final dIdx in valid) {
          final d = remoteDisplays[dIdx];
          final aspect =
              (d.width > 0 && d.height > 0) ? d.width / d.height : 16 / 9;
          final w = slotH * aspect;
          layers.add(SolunarCanvasLayer(
            displayIndex: dIdx,
            canvasRect: Rect.fromLTWH(curX, topY, w, slotH),
            zIndex: z++,
          ));
          curX += w;
        }
      }
    }
    return layers;
  }

  /// Exact mouse hit-test against zero-overdraw visible pieces on one monitor.
  ///
  /// When [lockedDisplayIndex] is provided (e.g. during an active mouse drag
  /// that started on a lower occluded layer), projects [normPos] onto that
  /// display's full un-occluded layer rect so dragging a selection marquee
  /// across an overlapping upper layer continues smoothly without jumping.
  static ({int displayIndex, Offset point, Rect displayRect})?
      hitTestMonitorPoint({
    required Offset normPos,
    required List<SolunarVisiblePiece> pieces,
    required List<Display> remoteDisplays,
    bool clampNearest = false,
    int? lockedDisplayIndex,
    bool useLogicalScale = false,
  }) {
    if (pieces.isEmpty) return null;

    if (lockedDisplayIndex != null &&
        lockedDisplayIndex >= 0 &&
        lockedDisplayIndex < remoteDisplays.length) {
      SolunarVisiblePiece? refPiece;
      double bestArea = -1.0;
      for (final p in pieces) {
        if (p.displayIndex == lockedDisplayIndex &&
            p.srcUv.width > 1e-4 &&
            p.srcUv.height > 1e-4 &&
            p.dstNorm.width > 1e-4 &&
            p.dstNorm.height > 1e-4) {
          final area = p.dstNorm.width * p.dstNorm.height;
          if (area > bestArea) {
            bestArea = area;
            refPiece = p;
          }
        }
      }
      if (refPiece != null) {
        final d = remoteDisplays[lockedDisplayIndex];
        final scale = (useLogicalScale && d.scale > 1.0) ? d.scale : 1.0;
        final logicalW = d.width / scale;
        final logicalH = d.height / scale;
        final fullW = refPiece.dstNorm.width / refPiece.srcUv.width;
        final fullH = refPiece.dstNorm.height / refPiece.srcUv.height;
        final fullLeft = refPiece.dstNorm.left - refPiece.srcUv.left * fullW;
        final fullTop = refPiece.dstNorm.top - refPiece.srcUv.top * fullH;
        final u = ((normPos.dx - fullLeft) / fullW).clamp(0.0, 1.0);
        final v = ((normPos.dy - fullTop) / fullH).clamp(0.0, 1.0);
        final rx = d.x + u * logicalW;
        final ry = d.y + v * logicalH;
        return (
          displayIndex: lockedDisplayIndex,
          point: Offset(rx, ry),
          displayRect: Rect.fromLTWH(d.x, d.y, logicalW, logicalH),
        );
      }
    }

    SolunarVisiblePiece? matched;
    for (final p in pieces) {
      if (normPos.dx >= p.dstNorm.left &&
          normPos.dx <= p.dstNorm.right &&
          normPos.dy >= p.dstNorm.top &&
          normPos.dy <= p.dstNorm.bottom) {
        matched = p;
        break;
      }
    }
    if (matched == null && clampNearest) {
      double bestDist = double.infinity;
      for (final p in pieces) {
        final cx = normPos.dx.clamp(p.dstNorm.left, p.dstNorm.right);
        final cy = normPos.dy.clamp(p.dstNorm.top, p.dstNorm.bottom);
        final dx = normPos.dx - cx;
        final dy = normPos.dy - cy;
        final dist = dx * dx + dy * dy;
        if (dist < bestDist) {
          bestDist = dist;
          matched = p;
        }
      }
    }
    if (matched == null) return null;
    if (matched.displayIndex < 0 ||
        matched.displayIndex >= remoteDisplays.length) {
      return null;
    }
    final d = remoteDisplays[matched.displayIndex];
    final scale = (useLogicalScale && d.scale > 1.0) ? d.scale : 1.0;
    final logicalW = d.width / scale;
    final logicalH = d.height / scale;
    final localU = matched.dstNorm.width > 0
        ? ((normPos.dx - matched.dstNorm.left) / matched.dstNorm.width)
            .clamp(0.0, 1.0)
        : 0.0;
    final localV = matched.dstNorm.height > 0
        ? ((normPos.dy - matched.dstNorm.top) / matched.dstNorm.height)
            .clamp(0.0, 1.0)
        : 0.0;
    final u = (matched.srcUv.left + localU * matched.srcUv.width).clamp(0.0, 1.0);
    final v = (matched.srcUv.top + localV * matched.srcUv.height).clamp(0.0, 1.0);
    final rx = d.x + u * logicalW;
    final ry = d.y + v * logicalH;
    return (
      displayIndex: matched.displayIndex,
      point: Offset(rx, ry),
      displayRect: Rect.fromLTWH(d.x, d.y, logicalW, logicalH),
    );
  }

  /// Maps a remote desktop cursor `(rx, ry)` back to normalized `[0..1]` monitor
  /// coordinates if it falls inside any visible piece on this monitor.
  static Offset? remoteToMonitorNorm({
    required double rx,
    required double ry,
    required List<SolunarVisiblePiece> pieces,
    required List<Display> remoteDisplays,
    bool useLogicalScale = false,
  }) {
    for (final p in pieces) {
      if (p.displayIndex < 0 || p.displayIndex >= remoteDisplays.length) {
        continue;
      }
      final d = remoteDisplays[p.displayIndex];
      if (d.width <= 0 || d.height <= 0) continue;
      final scale = (useLogicalScale && d.scale > 1.0) ? d.scale : 1.0;
      final logicalW = d.width / scale;
      final logicalH = d.height / scale;
      if (rx < d.x || rx > d.x + logicalW || ry < d.y || ry > d.y + logicalH) {
        continue;
      }
      final u = (rx - d.x) / logicalW;
      final v = (ry - d.y) / logicalH;
      if (u >= p.srcUv.left &&
          u <= p.srcUv.right &&
          v >= p.srcUv.top &&
          v <= p.srcUv.bottom) {
        final localU = p.srcUv.width > 0 ? (u - p.srcUv.left) / p.srcUv.width : 0.0;
        final localV = p.srcUv.height > 0 ? (v - p.srcUv.top) / p.srcUv.height : 0.0;
        return Offset(
          p.dstNorm.left + localU * p.dstNorm.width,
          p.dstNorm.top + localV * p.dstNorm.height,
        );
      }
    }
    return null;
  }
}
