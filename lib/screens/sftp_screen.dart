import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:path_provider/path_provider.dart';
import '../main.dart';
import '../models/host.dart';
import '../services/i18n.dart';
import '../services/ssh_connect_service.dart';
import '../services/storage_service.dart';
import 'sftp_editor_screen.dart';

/// Explorador SFTP. Se puede abrir de dos formas:
/// - con [client]: reutiliza la sesión SSH de un terminal ya conectado
/// - con [host]: conexión propia (menú del host en Keychain), se cierra al salir
class SftpScreen extends StatefulWidget {
  final SSHClient? client;
  final Host? host;
  /// Máquina para los favoritos cuando se abre con [client] (desde un terminal)
  final String? favKey;
  const SftpScreen({super.key, this.client, this.host, this.favKey})
      : assert(client != null || host != null);

  @override
  State<SftpScreen> createState() => _SftpScreenState();
}

class _SftpScreenState extends State<SftpScreen> {
  late SftpClient _sftp;
  SshConnection? _ownConn; // conexión propia (modo host), hay que cerrarla
  String _currentPath = '/';
  List<SftpName> _items = [];
  bool _loading = true;
  String? _error;
  final List<String> _pathStack = ['/'];
  bool _initialized = false;
  Set<String> _linkDirs = {}; // enlaces simbólicos que apuntan a carpetas

  bool _isDir(SftpName i) =>
      i.attr.isDirectory || _linkDirs.contains(i.filename);

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    // Cerrar el canal SFTP: abierto desde un terminal, quedaba vivo en el
    // servidor hasta cerrar la pestaña (uno por cada vez que se abría).
    if (_initialized) {
      try { _sftp.close(); } catch (_) {}
    }
    _ownConn?.close();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      SSHClient client;
      if (widget.client != null) {
        client = widget.client!;
      } else {
        _ownConn = await SshConnectService.connect(
          widget.host!,
          onHostkeyMismatch: (h, stored, current) => mounted
              ? SshConnectService.showMismatchDialog(
                  context, h, stored, current)
              : Future.value(false),
        );
        client = _ownConn!.client;
      }
      _sftp = await client.sftp();
      _initialized = true;
      await _listDir('/');
    } catch (e) {
      if (mounted) {
        setState(() { _error = humanizeSshError(e); _loading = false; });
      }
    }
  }

  Future<void> _listDir(String path) async {
    if (!_initialized) return;
    setState(() { _loading = true; _error = null; });
    try {
      final items = await _sftp.listdir(path);
      // Enlaces simbólicos: listdir no los sigue (/bin, /lib, muchos de
      // /mnt…) y no se podía entrar. Se mira a dónde apuntan (stat sí sigue
      // el enlace); un enlace roto o sin permiso se queda como fichero.
      final base = path == '/' ? '' : path;
      final links = items
          .where((i) => i.attr.isSymbolicLink && i.filename != '..')
          .take(300)
          .toList();
      final linkDirs = <String>{};
      await Future.wait(links.map((i) async {
        try {
          final st = await _sftp.stat('$base/${i.filename}');
          if (st.isDirectory) linkDirs.add(i.filename);
        } catch (_) {}
      }));
      bool dir(SftpName i) =>
          i.attr.isDirectory || linkDirs.contains(i.filename);
      items.sort((a, b) {
        if (dir(a) != dir(b)) {
          return dir(a) ? -1 : 1;
        }
        return a.filename.compareTo(b.filename);
      });
      if (!mounted) return;
      setState(() {
        _linkDirs = linkDirs;
        _currentPath = path;
        _items = items.where((i) => i.filename != '.').toList();
        _loading = false;
      });
    } catch (e) {
      setState(() { _error = e.toString(); _loading = false; });
    }
  }

  void _navigate(SftpName item) {
    if (!_isDir(item)) return;
    if (item.filename == '..') {
      if (_pathStack.length > 1) {
        _pathStack.removeLast();
        _listDir(_pathStack.last);
      }
      return;
    }
    final newPath = _currentPath == '/'
        ? '/${item.filename}'
        : '$_currentPath/${item.filename}';
    _pathStack.add(newPath);
    _listDir(newPath);
  }

  // ── Ir a una ruta y favoritos ──────────────────────────────────────────────
  String get _favMachine =>
      widget.host?.hostname ?? widget.favKey ?? 'default';

  /// Va a [path] dejando la pila de «atrás» con sus carpetas padre
  Future<void> _goTo(String path) async {
    var p = path.trim();
    if (p.isEmpty) return;
    if (!p.startsWith('/')) {
      p = _currentPath == '/' ? '/$p' : '$_currentPath/$p';
    }
    final parts = p.split('/').where((x) => x.isNotEmpty && x != '.').toList();
    final norm = <String>[];
    for (final x in parts) {
      if (x == '..') {
        if (norm.isNotEmpty) norm.removeLast();
      } else {
        norm.add(x);
      }
    }
    final stack = ['/'];
    for (var i = 0; i < norm.length; i++) {
      stack.add('/${norm.sublist(0, i + 1).join('/')}');
    }
    final prevStack = List<String>.from(_pathStack);
    _pathStack
      ..clear()
      ..addAll(stack);
    await _listDir(stack.last);
    if (_error != null) {
      // No existe o sin permiso: volver a donde se estaba
      _snack(_error!, error: true);
      _pathStack
        ..clear()
        ..addAll(prevStack);
      await _listDir(prevStack.last);
    }
  }

  Future<void> _askGoTo() async {
    final ctrl = TextEditingController(text: _currentPath);
    final path = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(tr('Go to path'),
            style: const TextStyle(color: kTextPri, fontSize: 16)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          autocorrect: false,
          style: const TextStyle(color: kTextPri, fontFamily: 'JetBrainsMono'),
          decoration: const InputDecoration(hintText: '/tankSSD/apps'),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('Cancel'), style: const TextStyle(color: kTextSec)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: Text(tr('Go'), style: const TextStyle(color: kAccent)),
          ),
        ],
      ),
    );
    if (path != null) await _goTo(path);
  }

  Future<void> _favorites() async {
    final favs = await StorageService.getSftpFavs(_favMachine);
    if (!mounted) return;
    final here = _currentPath;
    final isFav = favs.contains(here);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: kSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: Icon(isFav ? Icons.star : Icons.star_border,
                  color: kAccent),
              title: Text(
                  isFav ? tr('Remove this folder') : tr('Add this folder'),
                  style: const TextStyle(color: kTextPri)),
              subtitle: Text(here,
                  style: const TextStyle(color: kTextSec, fontSize: 12)),
              onTap: () async {
                Navigator.pop(ctx);
                isFav ? favs.remove(here) : favs.add(here);
                favs.sort();
                await StorageService.saveSftpFavs(_favMachine, favs);
                _snack(isFav ? tr('Removed from favorites') : tr('Added to favorites'));
              },
            ),
            if (favs.isNotEmpty) const Divider(height: 1, color: kDivider),
            for (final f in favs)
              ListTile(
                leading: const Icon(Icons.folder, color: Color(0xFFFFD93D)),
                title: Text(f,
                    style: const TextStyle(
                        color: kTextPri, fontFamily: 'JetBrainsMono',
                        fontSize: 13)),
                onTap: () {
                  Navigator.pop(ctx);
                  _goTo(f);
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _edit(SftpName item) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SftpEditorScreen(
            sftp: _sftp, path: _remotePath(item.filename)),
      ),
    );
    if (mounted) _listDir(_currentPath);
  }

  String _remotePath(String filename) =>
      _currentPath == '/' ? '/$filename' : '$_currentPath/$filename';

  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor:
          error ? kError.withOpacity(0.2) : kSuccess.withOpacity(0.2),
    ));
  }

  /// Diálogo de progreso. [progress] va de 0 a 1; null = indeterminado.
  ValueNotifier<double?>? _progress;

  void _showProgress(String title) {
    _progress = ValueNotifier<double?>(null);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(title,
            style: const TextStyle(color: kTextPri, fontSize: 15)),
        content: ValueListenableBuilder<double?>(
          valueListenable: _progress!,
          builder: (_, v, __) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(
                value: v,
                color: kAccent,
                backgroundColor: kDivider,
              ),
              const SizedBox(height: 10),
              Text(
                v == null ? '…' : '${(v * 100).toStringAsFixed(0)} %',
                style: const TextStyle(color: kTextSec, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _hideProgress() {
    if (_progress != null && mounted) Navigator.pop(context);
    _progress = null;
  }

  // Descarga por streaming a un temporal y después deja elegir dónde guardarlo
  // (Descargas por defecto) con el diálogo del sistema.
  Future<void> _downloadFile(SftpName item) async {
    final remotePath = _remotePath(item.filename);
    final total = item.attr.size ?? 0;
    _showProgress('${Tr.es ? 'Descargando' : 'Downloading'} ${item.filename}');
    File? tmp;
    try {
      final file = await _sftp.open(remotePath, mode: SftpFileOpenMode.read);
      final dir = await getTemporaryDirectory();
      tmp = File('${dir.path}/${item.filename}');
      final sink = tmp.openWrite();
      var done = 0;
      await for (final chunk in file.read()) {
        sink.add(chunk);
        done += chunk.length;
        if (total > 0) _progress?.value = done / total;
      }
      await sink.close();
      await file.close();
      _hideProgress();

      final saved = await FlutterFileDialog.saveFile(
        params: SaveFileDialogParams(
          sourceFilePath: tmp.path,
          fileName: item.filename,
        ),
      );
      _snack(saved != null
          ? '✓ ${item.filename} ${Tr.es ? 'guardado' : 'saved'}'
          : tr('Download cancelled'));
    } catch (e) {
      _hideProgress();
      _snack('Error: $e', error: true);
    } finally {
      try { await tmp?.delete(); } catch (_) {}
    }
  }

  // Sube desde la ruta local en streaming (sin cargar el fichero en RAM).
  Future<void> _uploadFile() async {
    final result = await FilePicker.platform.pickFiles(withData: false);
    if (result == null || result.files.isEmpty) return;
    final picked = result.files.first;
    final localPath = picked.path;
    if (localPath == null) return;

    final remotePath = _remotePath(picked.name);
    // Ya existe: preguntar antes de machacarlo
    if (_items.any((i) => i.filename == picked.name)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: kCard,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Text(tr('File already exists'),
              style: const TextStyle(color: kTextPri, fontSize: 16)),
          content: Text(
              Tr.es
                  ? '«${picked.name}» ya está en esta carpeta. ¿Reemplazarlo?'
                  : '"${picked.name}" is already in this folder. Replace it?',
              style: const TextStyle(color: kTextSec)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('Cancel'), style: const TextStyle(color: kTextSec)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('Replace'), style: const TextStyle(color: kError)),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    final local = File(localPath);
    final total = await local.length();
    _showProgress('${Tr.es ? 'Subiendo' : 'Uploading'} ${picked.name}');
    try {
      final file = await _sftp.open(
        remotePath,
        mode: SftpFileOpenMode.write |
            SftpFileOpenMode.create |
            SftpFileOpenMode.truncate,
      );
      var done = 0;
      final stream = local.openRead().map((chunk) {
        done += chunk.length;
        if (total > 0) _progress?.value = done / total;
        return Uint8List.fromList(chunk);
      });
      await file.write(stream);
      await file.close();
      _hideProgress();
      await _listDir(_currentPath);
      _snack('✓ ${picked.name} ${Tr.es ? 'subido' : 'uploaded'}');
    } catch (e) {
      _hideProgress();
      _snack('Upload failed: $e', error: true);
    }
  }

  // ── Operaciones de fichero (pulsación larga) ───────────────────────────────
  Future<void> _mkdir() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(tr('New folder'), style: TextStyle(color: kTextPri)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: kTextPri),
          decoration: InputDecoration(labelText: tr('Name')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('Cancel'), style: TextStyle(color: kTextSec)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('Create'), style: TextStyle(color: kAccent)),
          ),
        ],
      ),
    );
    if (ok != true || ctrl.text.trim().isEmpty) return;
    try {
      await _sftp.mkdir(_remotePath(ctrl.text.trim()));
      await _listDir(_currentPath);
    } catch (e) {
      _snack('Error: $e', error: true);
    }
  }

  Future<void> _renameItem(SftpName item) async {
    final ctrl = TextEditingController(text: item.filename);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(tr('Rename'), style: TextStyle(color: kTextPri)),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          style: const TextStyle(color: kTextPri),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('Cancel'), style: TextStyle(color: kTextSec)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('Rename'), style: TextStyle(color: kAccent)),
          ),
        ],
      ),
    );
    final newName = ctrl.text.trim();
    if (ok != true || newName.isEmpty || newName == item.filename) return;
    try {
      await _sftp.rename(_remotePath(item.filename), _remotePath(newName));
      await _listDir(_currentPath);
    } catch (e) {
      _snack('Error: $e', error: true);
    }
  }

  Future<void> _deleteItem(SftpName item) async {
    final isDir = item.attr.isDirectory;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: kCard,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: Text(tr(isDir ? 'Delete folder' : 'Delete file'),
            style: const TextStyle(color: kTextPri)),
        content: Text(
          Tr.es
              ? '¿Eliminar "${item.filename}"?'
              : 'Delete "${item.filename}"?',
          style: const TextStyle(color: kTextSec),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('Cancel'), style: TextStyle(color: kTextSec)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('Delete'), style: TextStyle(color: kError)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final path = _remotePath(item.filename);
    try {
      if (isDir) {
        await _sftp.rmdir(path);
      } else {
        await _sftp.remove(path);
      }
      await _listDir(_currentPath);
    } catch (e) {
      if (!isDir) {
        _snack('Error: $e', error: true);
        return;
      }
      // Carpeta con contenido: segunda confirmación, explícita
      if (!mounted) return;
      final all = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: kCard,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Text(tr('Folder not empty'),
              style: const TextStyle(color: kError, fontSize: 16)),
          content: Text(
              Tr.es
                  ? '«${item.filename}» tiene contenido. ¿Borrar la carpeta y TODO lo que hay dentro? No se puede deshacer.'
                  : '"${item.filename}" is not empty. Delete the folder and EVERYTHING inside? This cannot be undone.',
              style: const TextStyle(color: kTextSec)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('Cancel'), style: const TextStyle(color: kTextSec)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('Delete all'), style: const TextStyle(color: kError)),
            ),
          ],
        ),
      );
      if (all != true) return;
      _showProgress('${tr('Deleting')} ${item.filename}');
      try {
        await _deleteTree(path);
        _hideProgress();
        await _listDir(_currentPath);
      } catch (e2) {
        _hideProgress();
        _snack('Error: $e2', error: true);
        await _listDir(_currentPath);
      }
    }
  }

  // Borrado recursivo. Los enlaces simbólicos se borran como enlace (listdir
  // no los sigue): nunca se entra en lo que apuntan.
  Future<void> _deleteTree(String dir) async {
    for (final e in await _sftp.listdir(dir)) {
      if (e.filename == '.' || e.filename == '..') continue;
      final p = '$dir/${e.filename}';
      if (e.attr.isDirectory) {
        await _deleteTree(p);
      } else {
        await _sftp.remove(p);
      }
    }
    await _sftp.rmdir(dir);
  }

  void _showItemMenu(SftpName item) {
    if (item.filename == '..') return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: kSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(_iconFor(item), color: _colorFor(item), size: 20),
              title: Text(item.filename,
                  style: const TextStyle(color: kTextPri, fontSize: 14)),
              subtitle: _isDir(item)
                  ? null
                  : Text(_formatSize(item.attr.size),
                      style: const TextStyle(color: kTextSec, fontSize: 11)),
            ),
            const Divider(height: 1, color: kDivider),
            if (!_isDir(item) &&
                (item.attr.size ?? 0) <= SftpEditorScreen.maxBytes)
              ListTile(
                leading: const Icon(Icons.edit_note, color: kAccent, size: 20),
                title: Text(tr('Edit'), style: const TextStyle(color: kTextPri)),
                onTap: () {
                  Navigator.pop(ctx);
                  _edit(item);
                },
              ),
            if (!_isDir(item))
              ListTile(
                leading: const Icon(Icons.download_outlined,
                    color: kAccent, size: 20),
                title: Text(tr('Download'),
                    style: TextStyle(color: kTextPri)),
                onTap: () {
                  Navigator.pop(ctx);
                  _downloadFile(item);
                },
              ),
            ListTile(
              leading: const Icon(Icons.drive_file_rename_outline,
                  color: kAccent2, size: 20),
              title:
                  Text(tr('Rename'), style: TextStyle(color: kTextPri)),
              onTap: () {
                Navigator.pop(ctx);
                _renameItem(item);
              },
            ),
            ListTile(
              leading:
                  const Icon(Icons.delete_outline, color: kError, size: 20),
              title: Text(tr('Delete'), style: TextStyle(color: kError)),
              onTap: () {
                Navigator.pop(ctx);
                _deleteItem(item);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  String _formatSize(int? size) {
    if (size == null || size == 0) return '';
    if (size < 1024) return '$size B';
    if (size < 1048576) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1073741824) return '${(size / 1048576).toStringAsFixed(1)} MB';
    return '${(size / 1073741824).toStringAsFixed(1)} GB';
  }

  IconData _iconFor(SftpName item) {
    if (_isDir(item)) {
      return item.attr.isSymbolicLink ? Icons.folder_special_outlined : Icons.folder;
    }
    final ext = item.filename.split('.').last.toLowerCase();
    switch (ext) {
      case 'txt': case 'log': case 'conf': case 'yml': case 'yaml':
      case 'json': case 'sh': case 'py': case 'js': case 'ts':
        return Icons.description_outlined;
      case 'zip': case 'tar': case 'gz': case 'bz2': case 'xz':
        return Icons.folder_zip_outlined;
      case 'png': case 'jpg': case 'jpeg': case 'gif': case 'webp':
        return Icons.image_outlined;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }

  Color _colorFor(SftpName item) {
    if (_isDir(item)) return const Color(0xFFFFD93D);
    final ext = item.filename.split('.').last.toLowerCase();
    if (['sh', 'py', 'js', 'ts', 'rb'].contains(ext)) return kAccent2;
    if (['zip', 'tar', 'gz'].contains(ext)) return kAccent;
    if (['png', 'jpg', 'jpeg', 'gif'].contains(ext)) return const Color(0xFF6BCB77);
    return kTextSec;
  }

  @override
  Widget build(BuildContext context) {
    // Atrás de Android: sube de carpeta; en la raíz del recorrido, sale
    return PopScope(
      canPop: _pathStack.length <= 1,
      onPopInvoked: (didPop) {
        if (didPop || _pathStack.length <= 1) return;
        _pathStack.removeLast();
        _listDir(_pathStack.last);
      },
      child: Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        backgroundColor: kSurface,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
                widget.host != null
                    ? 'SFTP — ${widget.host!.name}'
                    : 'SFTP',
                style: const TextStyle(fontSize: 16)),
            // Tocar la ruta = escribir otra
            GestureDetector(
              onTap: _initialized ? _askGoTo : null,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Flexible(
                  child: Text(
                    _currentPath,
                    style: const TextStyle(fontSize: 11, color: kTextSec),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(Icons.edit, size: 11, color: kTextSec),
              ]),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.star_border, color: kTextSec),
            tooltip: tr('Favorites'),
            onPressed: _initialized ? _favorites : null,
          ),
          IconButton(
            icon: const Icon(Icons.create_new_folder_outlined, color: kTextSec),
            tooltip: tr('New folder'),
            onPressed: _mkdir,
          ),
          IconButton(
            icon: const Icon(Icons.upload_file_outlined, color: kTextSec),
            tooltip: tr('Upload file'),
            onPressed: _uploadFile,
          ),
          IconButton(
            icon: const Icon(Icons.refresh, color: kTextSec),
            onPressed: () => _listDir(_currentPath),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: _loading
          ? const Center(
              child: CircularProgressIndicator(color: kAccent),
            )
          : _error != null
              ? Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.error_outline,
                          size: 48, color: kError),
                      const SizedBox(height: 12),
                      Text(_error!,
                          style: const TextStyle(color: kTextSec),
                          textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                            backgroundColor: kCard),
                        onPressed: () {
                          if (_initialized) {
                            _listDir(_currentPath);
                          } else {
                            setState(() { _loading = true; _error = null; });
                            _init();
                          }
                        },
                        child: Text(tr('Retry')),
                      ),
                    ],
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 8),
                  itemCount: _items.length,
                  itemBuilder: (_, i) {
                    final item = _items[i];
                    final isDir = _isDir(item);
                    final color = _colorFor(item);
                    return Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () =>
                            isDir ? _navigate(item) : _showItemMenu(item),
                        onLongPress: () => _showItemMenu(item),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 8),
                          child: Row(
                            children: [
                              Icon(_iconFor(item), size: 20, color: color),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.filename,
                                      style: const TextStyle(
                                          color: kTextPri, fontSize: 14),
                                    ),
                                    if (!isDir &&
                                        item.attr.size != null &&
                                        item.attr.size! > 0)
                                      Text(
                                        _formatSize(item.attr.size),
                                        style: const TextStyle(
                                            color: kTextSec, fontSize: 11),
                                      ),
                                  ],
                                ),
                              ),
                              if (isDir)
                                const Icon(Icons.chevron_right,
                                    color: kTextSec, size: 18)
                              else
                                IconButton(
                                  icon: const Icon(Icons.download_outlined,
                                      size: 18, color: kTextSec),
                                  onPressed: () => _downloadFile(item),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
    ),
    );
  }
}
