import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'image_inspector_dialog.dart';

/// Drop-in replacement for `Image.asset` with dev-time editing.
///
/// In **debug**:
///  - tries to load an override from Firebase Storage at [exportPath]
///  - tap opens the image inspector dialog
///  - save writes PNG to Storage + a metadata doc in Firestore
///
/// In **release**:
///  - behaves like a normal `Image.asset` (no editing, no Firebase I/O).
class EditableFirebaseImage extends StatefulWidget {
  /// Fallback asset path, e.g. 'assets/images/sample.png'.
  /// This is what `Image.asset` will use when no override is present.
  final String assetPath;

  /// Path used in Firebase Storage **and** by your export script.
  /// This is relative to your repo root, not forced to `lib/`.
  /// Examples:
  ///  - 'lib/assets/images/sample.png'          (default)
  ///  - 'android/app/src/main/res/drawable/x.png'
  final String exportPath;

  // ---- "Image"-like arguments so your agent can treat this like Image.asset ----

  final double? width;
  final double? height;
  final BoxFit? fit;
  final AlignmentGeometry alignment;
  final ImageRepeat repeat;
  final FilterQuality filterQuality;
  final Color? color;
  final BlendMode? colorBlendMode;
  final bool matchTextDirection;
  final Rect? centerSlice;
  final String? semanticLabel;
  final bool excludeFromSemantics;
  final bool gaplessPlayback;
  final bool isAntiAlias;
  final String? package;

  const EditableFirebaseImage.asset(
    this.assetPath, {
    super.key,
    String? exportPath,
    this.width,
    this.height,
    this.fit,
    this.alignment = Alignment.center,
    this.repeat = ImageRepeat.noRepeat,
    this.filterQuality = FilterQuality.low,
    this.color,
    this.colorBlendMode,
    this.matchTextDirection = false,
    this.centerSlice,
    this.semanticLabel,
    this.excludeFromSemantics = false,
    this.gaplessPlayback = false,
    this.isAntiAlias = false,
    this.package,
  }) : exportPath = exportPath ?? 'lib/$assetPath';

  @override
  State<EditableFirebaseImage> createState() => _EditableFirebaseImageState();
}

class _EditableFirebaseImageState extends State<EditableFirebaseImage> {
  Uint8List? _bytes; // override PNG from Firebase (debug only)
  bool _loading = true;
  String? _error;

  // For web: download URL instead of getData() raw bytes.
  String? _webUrl;

  // Global placeholder asset used when neither Firebase nor the requested asset works.
  static const String _placeholderAssetPath = 'assets/images/placeholder.png';

  // Safety timeout so UI never hangs forever.
  static const Duration _storageTimeout = Duration(seconds: 3);

  String get _storagePath => widget.exportPath;

  /// Firestore doc ID derived from [exportPath], since doc IDs
  /// cannot contain slashes.
  String get _docId {
    final bytes = utf8.encode(widget.exportPath);
    return base64Url.encode(bytes); // stable, filesystem-agnostic
  }

  @override
  void initState() {
    super.initState();
    _loadFromFirebaseStorage();
  }

  Future<void> _loadFromFirebaseStorage() async {
    setState(() {
      _loading = true;
      _error = null;
    });

    // In release we don't even bother talking to Firebase.
    if (!kDebugMode) {
      setState(() => _loading = false);
      return;
    }

    try {
      final ref = FirebaseStorage.instance.ref(_storagePath);

      if (kIsWeb) {
        // Web: use URL to avoid getData() interop issues.
        final url = await ref.getDownloadURL().timeout(
          _storageTimeout,
          onTimeout: () => throw TimeoutException('Firebase Storage getDownloadURL timeout'),
        );

        if (mounted) setState(() => _webUrl = url);
      } else {
        // Mobile / desktop: raw bytes are fine.
        final data = await ref
            .getData(10 * 1024 * 1024)
            .timeout(_storageTimeout, onTimeout: () => throw TimeoutException('Firebase Storage getData timeout'));

        if (data != null && mounted) setState(() => _bytes = data);
      }
    } on FirebaseException catch (e) {
      // This is the key part: handle "no object" and any other error
      // without hanging the spinner.
      debugPrint('Firebase Storage load error: $e');

      if (!mounted) return;

      setState(() {
        // If object is missing, we just silently fall back to asset/placeholder.
        if (e.code == 'object-not-found') {
          _error = null;
          _webUrl = null;
          _bytes = null;
        } else {
          _error = e.message ?? e.code;
        }
      });
    } on TimeoutException catch (e) {
      debugPrint('Firebase Storage timeout: $e');
      if (!mounted) return;
      setState(() {
        _error = 'Storage timeout';
        _webUrl = null;
        _bytes = null;
      });
    } catch (e) {
      debugPrint('Unexpected load error: $e');
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _webUrl = null;
        _bytes = null;
      });
    } finally {
      if (mounted) {
        setState(() {
          _loading = false; // 🔥 always stop the spinner
        });
      }
    }
  }

  Future<void> _saveToFirebase(Uint8List bytes, {required String contentType}) async {
    final storageRef = FirebaseStorage.instance.ref(_storagePath);

    try {
      await storageRef.putData(bytes, SettableMetadata(contentType: contentType));
    } on FirebaseException catch (e) {
      debugPrint('Storage upload error: $e');
    }

    final docRef = FirebaseFirestore.instance.collection('editable_images').doc(_docId);

    await docRef.set({
      'assetPath': widget.assetPath,
      'storagePath': _storagePath,
      'contentType': contentType,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    // On web, after a save, refresh URL so another reload uses the latest.
    if (kIsWeb && kDebugMode) {
      try {
        final ref = FirebaseStorage.instance.ref(_storagePath);
        final url = await ref.getDownloadURL();
        if (mounted) {
          setState(() {
            _webUrl = url;
            _error = null;
          });
        }
      } catch (e) {
        debugPrint('Error refreshing download URL after save: $e');
      }
    }
  }

  Future<void> _openInspector() async {
    if (!kDebugMode) return;

    final result = await showDialog<ImageSelectionResult?>(
      context: context,
      builder: (ctx) => ImageInspectorDialog(imagePath: widget.assetPath, initialBytes: _bytes),
    );

    if (result == null) return;
    if (!mounted) return;

    setState(() {
      _bytes = result.bytes;
      _error = null;
    });

    await _saveToFirebase(
      result.bytes,
      contentType: result.contentType, // currently always 'image/png'
    );
  }

  ImageProvider _buildProvider() {
    // Priority:
    // 1. In debug: in-memory edited bytes (any platform)
    // 2. In debug + web: download URL from Firebase
    // 3. Asset fallback (your assetPath)
    if (kDebugMode && _bytes != null) {
      return MemoryImage(_bytes!);
    }

    if (kDebugMode && kIsWeb && _webUrl != null && _bytes == null) {
      return NetworkImage(_webUrl!);
    }

    // Normal asset fallback.
    return AssetImage(widget.assetPath, package: widget.package);
  }

  Widget _buildImageFromProvider(ImageProvider provider) {
    return Image(
      image: provider,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      alignment: widget.alignment,
      repeat: widget.repeat,
      filterQuality: widget.filterQuality,
      color: widget.color,
      colorBlendMode: widget.colorBlendMode,
      matchTextDirection: widget.matchTextDirection,
      centerSlice: widget.centerSlice,
      semanticLabel: widget.semanticLabel,
      excludeFromSemantics: widget.excludeFromSemantics,
      gaplessPlayback: widget.gaplessPlayback,
      isAntiAlias: widget.isAntiAlias,
      // If the main provider fails (no Firebase bytes/URL and asset missing),
      // fall back to the placeholder asset.
      errorBuilder: (context, error, stackTrace) {
        debugPrint('EditableFirebaseImage error for ${widget.assetPath}: $error');
        return Image.asset(
          _placeholderAssetPath,
          width: widget.width,
          height: widget.height,
          fit: widget.fit,
          alignment: widget.alignment,
          repeat: widget.repeat,
          filterQuality: widget.filterQuality,
          color: widget.color,
          colorBlendMode: widget.colorBlendMode,
          matchTextDirection: widget.matchTextDirection,
          centerSlice: widget.centerSlice,
          semanticLabel: widget.semanticLabel,
          excludeFromSemantics: widget.excludeFromSemantics,
          gaplessPlayback: widget.gaplessPlayback,
          isAntiAlias: widget.isAntiAlias,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return SizedBox(
        width: widget.width,
        height: widget.height,
        child: const Center(child: CircularProgressIndicator()),
      );
    }

    final provider = _buildProvider();
    final baseImage = _buildImageFromProvider(provider);

    // Release: pure Image widget, no editing, no Firebase reads.
    if (!kDebugMode) return baseImage;

    // Debug: clickable + border + optional error badge.
    return GestureDetector(
      onTap: _openInspector,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            baseImage,
            Positioned.fill(
              child: IgnorePointer(
                child: Container(
                  decoration: BoxDecoration(border: Border.all(color: Colors.purple.withOpacity(0.4), width: 1)),
                ),
              ),
            ),
            if (_error != null)
              Positioned(
                bottom: 4,
                left: 4,
                right: 4,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: Colors.red.withOpacity(0.8), borderRadius: BorderRadius.circular(4)),
                  child: Padding(
                    padding: const EdgeInsets.all(4.0),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: Colors.white, fontSize: 10),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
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
