import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import '../main.dart';
import '../services/i18n.dart';

/// Editor sencillo de ficheros de texto por SFTP (configs, compose, scripts),
/// para no pelearse con nano en la pantalla del móvil. Guarda sobre el mismo
/// fichero (conserva dueño y permisos). Límite 1 MB y solo texto UTF-8.
class SftpEditorScreen extends StatefulWidget {
  final SftpClient sftp;
  final String path;
  const SftpEditorScreen({super.key, required this.sftp, required this.path});

  static const maxBytes = 1024 * 1024;

  @override
  State<SftpEditorScreen> createState() => _SftpEditorScreenState();
}

class _SftpEditorScreenState extends State<SftpEditorScreen> {
  final _ctrl = TextEditingController();
  final _vScroll = ScrollController();
  String _original = '';
  bool _loading = true;
  bool _saving = false;
  String? _error;
  bool _crlf = false; // el fichero usaba fines de línea de Windows

  bool get _dirty => _ctrl.text != _original;
  String get _name => widget.path.split('/').last;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(() => setState(() {}));
    _load();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _vScroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final st = await widget.sftp.stat(widget.path);
      if ((st.size ?? 0) > SftpEditorScreen.maxBytes) {
        throw Exception(tr('File too large to edit here (max 1 MB)'));
      }
      final f = await widget.sftp.open(widget.path);
      final bytes = await f.readBytes();
      await f.close();
      if (bytes.contains(0)) {
        throw Exception(tr('This looks like a binary file'));
      }
      String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        throw Exception(tr('Not valid UTF-8 text'));
      }
      _crlf = text.contains('\r\n');
      if (_crlf) text = text.replaceAll('\r\n', '\n');
      _original = text;
      _ctrl.text = text;
      if (mounted) setState(() => _loading = false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString().replaceFirst('Exception: ', '');
          _loading = false;
        });
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      var text = _ctrl.text;
      if (_crlf) text = text.replaceAll('\n', '\r\n');
      final f = await widget.sftp.open(
        widget.path,
        mode: SftpFileOpenMode.write | SftpFileOpenMode.truncate,
      );
      await f.writeBytes(Uint8List.fromList(utf8.encode(text)));
      await f.close();
      _original = _ctrl.text;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('✓ $_name ${Tr.es ? 'guardado' : 'saved'}'),
        duration: const Duration(milliseconds: 1500),
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('${tr('Could not save')}: $e'),
        backgroundColor: kError.withOpacity(0.3),
      ));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // Salir con cambios sin guardar: preguntar
  Future<bool> _confirmDiscard() async {
    if (!_dirty) return true;
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(tr('Unsaved changes'),
            style: const TextStyle(color: kTextPri, fontSize: 16)),
        content: Text(
            Tr.es
                ? '¿Guardar los cambios de «$_name»?'
                : 'Save the changes to "$_name"?',
            style: const TextStyle(color: kTextSec)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'discard'),
            child: Text(tr('Discard'), style: const TextStyle(color: kError)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: Text(tr('Cancel'), style: const TextStyle(color: kTextSec)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: Text(tr('Save'), style: const TextStyle(color: kAccent)),
          ),
        ],
      ),
    );
    if (r == 'save') {
      await _save();
      return !_dirty;
    }
    return r == 'discard';
  }

  @override
  Widget build(BuildContext context) {
    final lines = '\n'.allMatches(_ctrl.text).length + 1;
    return PopScope(
      canPop: !_dirty,
      onPopInvoked: (didPop) async {
        if (didPop) return;
        if (await _confirmDiscard() && mounted) Navigator.pop(context);
      },
      child: Scaffold(
        backgroundColor: kBg,
        appBar: AppBar(
          backgroundColor: kSurface,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${_dirty ? '● ' : ''}$_name',
                  style: const TextStyle(fontSize: 16)),
              Text(
                '${widget.path} · $lines ${Tr.es ? 'líneas' : 'lines'}${_crlf ? ' · CRLF' : ''}',
                style: const TextStyle(fontSize: 11, color: kTextSec),
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          actions: [
            if (!_loading && _error == null)
              IconButton(
                tooltip: tr('Save'),
                icon: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: kAccent))
                    : Icon(Icons.save_outlined,
                        color: _dirty ? kAccent : kTextSec),
                onPressed: _dirty ? _save : null,
              ),
          ],
        ),
        body: _loading
            ? const Center(child: CircularProgressIndicator(color: kAccent))
            : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(_error!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: kError)),
                    ),
                  )
                : TextField(
                    controller: _ctrl,
                    scrollController: _vScroll,
                    maxLines: null,
                    expands: true,
                    keyboardType: TextInputType.multiline,
                    autocorrect: false,
                    enableSuggestions: false,
                    textCapitalization: TextCapitalization.none,
                    style: const TextStyle(
                      color: kTextPri,
                      fontFamily: 'JetBrainsMono',
                      fontSize: 13,
                      height: 1.35,
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      contentPadding: EdgeInsets.all(12),
                    ),
                  ),
      ),
    );
  }
}
