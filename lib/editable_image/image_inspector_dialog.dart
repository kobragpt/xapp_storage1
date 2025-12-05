// lib/dev_tools/image_inspector_dialog.dart
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'; // kIsWeb, compute
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:super_drag_and_drop/super_drag_and_drop.dart';

/// Result returned from the inspector dialog.
class ImageSelectionResult {
  final Uint8List bytes;
  final String contentType;
  final String fileExtension;

  const ImageSelectionResult({required this.bytes, required this.contentType, required this.fileExtension});
}

/// Message passed to the isolate/worker for conversion.
class _ConvertRequest {
  final Uint8List bytes;
  final String ext; // lowercase, no dot

  const _ConvertRequest(this.bytes, this.ext);
}

/// Result from the conversion worker.
class _ConvertResult {
  final Uint8List bytes;
  final String ext; // lowercase, no dot
  final String contentType;

  const _ConvertResult(this.bytes, this.ext, this.contentType);
}

/// Top-level helper: content-type from extension.
String guessContentTypeFromExt(String ext) {
  switch (ext.toLowerCase()) {
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'webp':
      return 'image/webp';
    case 'gif':
      return 'image/gif';
    case 'bmp':
      return 'image/bmp';
    case 'heic':
      return 'image/heic';
    case 'heif':
      return 'image/heif';
    case 'tif':
    case 'tiff':
      return 'image/tiff';
    default:
      return 'application/octet-stream';
  }
}

/// Synchronous convert worker (used by `compute` on native).
/// - TIFF / HEIC / HEIF ⇒ decode ⇒ RGB JPG
/// - others ⇒ passthrough
_ConvertResult _convertSync(_ConvertRequest req) {
  final origExt = req.ext.toLowerCase();
  final needsConvert = origExt == 'tif' || origExt == 'tiff' || origExt == 'heic' || origExt == 'heif';

  if (!needsConvert) {
    final ct = guessContentTypeFromExt(origExt);
    return _ConvertResult(req.bytes, origExt.isEmpty ? 'bin' : origExt, ct);
  }

  try {
    var decoded = img.decodeImage(req.bytes);
    if (decoded == null) {
      // Failed to decode → keep original bytes/format, just label correctly.
      final ct = guessContentTypeFromExt(origExt);
      return _ConvertResult(req.bytes, origExt.isEmpty ? 'bin' : origExt, ct);
    }

    // 🔥 Fix: if TIFF/HEIC was 1-channel (grayscale), expand to RGB so we
    // don't get a "red" image. R = G = B = luminance.
    if (decoded.numChannels == 1) {
      decoded = decoded.convert(numChannels: 3);
    }

    final jpgBytes = Uint8List.fromList(img.encodeJpg(decoded));
    return _ConvertResult(jpgBytes, 'jpg', 'image/jpeg');
  } catch (_) {
    final ct = guessContentTypeFromExt(origExt);
    return _ConvertResult(req.bytes, origExt.isEmpty ? 'bin' : origExt, ct);
  }
}

class ImageInspectorDialog extends StatefulWidget {
  final String imagePath; // fallback asset path
  final Uint8List? initialBytes; // existing bytes, if any

  const ImageInspectorDialog({super.key, required this.imagePath, this.initialBytes});

  @override
  State<ImageInspectorDialog> createState() => _ImageInspectorDialogState();
}

class _ImageInspectorDialogState extends State<ImageInspectorDialog> {
  Uint8List? _editingBytes;
  bool _loading = true;
  String? _errorText;

  bool _isHoveringDropRegion = false;
  bool _isProcessingDrop = false;

  // Current format for saving.
  String _currentExtension = 'png';
  String _currentContentType = 'image/png';

  /// Acceptable drag formats (files).
  static const List<FileFormat> _imageFormats = [
    Formats.png,
    Formats.jpeg,
    Formats.gif,
    Formats.webp,
    Formats.tiff,
    Formats.bmp,
    Formats.heic,
    Formats.heif,
  ];

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  Future<void> _loadInitial() async {
    try {
      if (widget.initialBytes != null) {
        _editingBytes = widget.initialBytes;
      } else {
        final data = await rootBundle.load(widget.imagePath);
        _editingBytes = data.buffer.asUint8List();
      }

      final path = widget.imagePath.toLowerCase();
      String ext = '';
      if (path.contains('.')) {
        ext = path.split('.').last;
      }
      if (ext.isEmpty) ext = 'png';

      _currentExtension = ext;
      _currentContentType = guessContentTypeFromExt(ext);
    } catch (_) {
      _editingBytes = null;
    } finally {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  void _setError(String? msg) {
    if (!mounted) return;
    setState(() {
      _errorText = msg;
    });
  }

  DropOperation _onDropOver(DropOverEvent event) {
    if (!mounted) return DropOperation.none;

    setState(() {
      _isHoveringDropRegion = true;
    });

    if (event.session.allowedOperations.contains(DropOperation.copy)) {
      return DropOperation.copy;
    }
    return DropOperation.none;
  }

  void _onDropEnter(DropEvent event) {
    if (!mounted) return;
    setState(() {
      _isHoveringDropRegion = true;
    });
  }

  void _onDropLeave(DropEvent event) {
    if (!mounted) return;
    setState(() {
      _isHoveringDropRegion = false;
      _isProcessingDrop = false;
    });
  }

  Future<_ConvertResult> _convertIfNeeded(Uint8List rawBytes, String ext) async {
    final req = _ConvertRequest(rawBytes, ext);
    if (kIsWeb) {
      // On web, `compute` doesn't give a real extra thread; just run sync.
      return _convertSync(req);
    } else {
      final res = await compute<_ConvertRequest, _ConvertResult>(_convertSync, req);
      return res;
    }
  }

  Future<void> _handleDrop(PerformDropEvent event) async {
    if (event.session.items.isEmpty) return;

    final item = event.session.items.first;
    final reader = item.dataReader;
    if (reader == null) return;

    setState(() {
      _errorText = null;
      _isProcessingDrop = true;
      _isHoveringDropRegion = false;
    });

    // Pick first supported image format.
    FileFormat? picked;
    for (final f in _imageFormats) {
      if (reader.canProvide(f)) {
        picked = f;
        break;
      }
    }

    if (picked == null) {
      _setError("Unsupported drop format. Drop an image file.");
      if (mounted) {
        setState(() {
          _isProcessingDrop = false;
        });
      }
      return;
    }

    reader.getFile(
      picked,
      (file) async {
        try {
          final stream = file.getStream();
          final bytes = await _collectBytes(stream);
          if (!mounted) return;

          // Infer extension from filename or picked format.
          final fileName = file.fileName;
          String ext = '';
          if (fileName != null && fileName.contains('.')) {
            ext = fileName.split('.').last.toLowerCase();
          } else {
            if (picked == Formats.png)
              ext = 'png';
            else if (picked == Formats.jpeg)
              ext = 'jpg';
            else if (picked == Formats.webp)
              ext = 'webp';
            else if (picked == Formats.gif)
              ext = 'gif';
            else if (picked == Formats.bmp)
              ext = 'bmp';
            else if (picked == Formats.heic)
              ext = 'heic';
            else if (picked == Formats.heif)
              ext = 'heif';
            else if (picked == Formats.tiff)
              ext = 'tif';
          }
          if (ext.isEmpty) ext = 'bin';

          // Convert if TIFF / HEIC / HEIF → JPG.
          final converted = await _convertIfNeeded(bytes, ext);

          if (!mounted) return;
          setState(() {
            _editingBytes = converted.bytes;
            _currentExtension = converted.ext;
            _currentContentType = converted.contentType;
            _errorText = null;
          });
        } catch (_) {
          _setError("Failed to read image data.");
        } finally {
          file.close();
          if (mounted) {
            setState(() {
              _isProcessingDrop = false;
            });
          }
        }
      },
      onError: (_) {
        _setError("Failed to read dropped file.");
        if (mounted) {
          setState(() {
            _isProcessingDrop = false;
          });
        }
      },
    );
  }

  Future<Uint8List> _collectBytes(Stream<List<int>> source) {
    final bytes = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>.sync();
    source.listen(
      bytes.add,
      onError: completer.completeError,
      onDone: () => completer.complete(bytes.takeBytes()),
      cancelOnError: true,
    );
    return completer.future;
  }

  bool get _previewSupported {
    final ext = _currentExtension.toLowerCase();
    if (ext == 'bin') return false;
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text("Edit image: ${widget.imagePath}"),
      content: SizedBox(
        width: 700,
        height: 420,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : Row(
                children: [
                  // LEFT: image preview
                  Expanded(
                    flex: 2,
                    child: Container(
                      color: Colors.black12,
                      child: _editingBytes == null
                          ? const Center(
                              child: Text("No image yet.\nDrop one on the right.", textAlign: TextAlign.center),
                            )
                          : _previewSupported
                          ? FittedBox(
                              fit: BoxFit.contain,
                              child: Image.memory(
                                _editingBytes!,
                                errorBuilder: (context, error, stackTrace) => Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(12.0),
                                    child: Text(
                                      "Preview failed for this image.\n"
                                      "It will still be saved as $_currentContentType.",
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : Center(
                              child: Padding(
                                padding: const EdgeInsets.all(12.0),
                                child: Text(
                                  "Preview not supported for this format ($_currentContentType).\n"
                                  "You can still save and use it.",
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 16),

                  // RIGHT: controls + drop zone
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          "Stored as original format\n"
                          "(TIFF / HEIC / HEIF are auto-converted to JPG)",
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        const SizedBox(height: 8),
                        if (_editingBytes != null)
                          Text(
                            "Size: ${_editingBytes!.lengthInBytes ~/ 1024} kB\n"
                            "Ext: .$_currentExtension\n"
                            "Type: $_currentContentType",
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        if (_errorText != null) ...[
                          const SizedBox(height: 8),
                          Text(_errorText!, style: const TextStyle(color: Colors.red, fontSize: 12)),
                        ],
                        const SizedBox(height: 16),

                        // Drop area
                        Expanded(
                          child: DropRegion(
                            formats: _imageFormats,
                            hitTestBehavior: HitTestBehavior.opaque,
                            onDropOver: _onDropOver,
                            onPerformDrop: _handleDrop,
                            onDropEnter: _onDropEnter,
                            onDropLeave: _onDropLeave,
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 150),
                              decoration: BoxDecoration(
                                border: Border.all(color: Colors.grey),
                                borderRadius: BorderRadius.circular(8),
                                color: _isHoveringDropRegion ? Colors.black.withOpacity(0.05) : Colors.transparent,
                              ),
                              child: Center(
                                child: _isProcessingDrop
                                    ? Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: const [
                                          CircularProgressIndicator(),
                                          SizedBox(height: 8),
                                          Text("Processing image...", textAlign: TextAlign.center),
                                        ],
                                      )
                                    : const Text(
                                        "Drag & drop an image here\n"
                                        "Accepted: PNG, JPEG, WebP, GIF, BMP, HEIC, HEIF, TIFF\n"
                                        "(TIFF / HEIC / HEIF will be converted to JPG)",
                                        textAlign: TextAlign.center,
                                      ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Buttons
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            TextButton(
                              onPressed: _isProcessingDrop ? null : () => Navigator.pop(context),
                              child: const Text("Cancel"),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              onPressed: _editingBytes == null || _isProcessingDrop
                                  ? null
                                  : () {
                                      Navigator.pop(
                                        context,
                                        ImageSelectionResult(
                                          bytes: _editingBytes!,
                                          contentType: _currentContentType,
                                          fileExtension: _currentExtension,
                                        ),
                                      );
                                    },
                              child: _isProcessingDrop
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(strokeWidth: 2),
                                    )
                                  : const Text("Save"),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
