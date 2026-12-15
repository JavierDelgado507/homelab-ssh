import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import '../main.dart';
import '../models/host.dart';
import '../screens/sftp_screen.dart';
import 'i18n.dart';
import 'storage_service.dart';

/// SFTP de un LXC visto desde el host Proxmox: saca su IP preguntando al host
/// por una conexión ya abierta (canal exec aparte, no toca ningún terminal).
/// Lo usan el terminal (botón SFTP tras `pct enter`) y la vista Proxmox.
Future<void> openLxcSftp(BuildContext context, SSHClient client, int id) async {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text('${Tr.es ? 'Resolviendo la IP del LXC' : 'Resolving the IP of LXC'} $id…'),
    duration: const Duration(milliseconds: 1200),
  ));
  try {
    String? ip;
    final cfg = utf8.decode(
        await client.run('pct config $id 2>/dev/null'),
        allowMalformed: true);
    ip = RegExp(r'ip=(\d+\.\d+\.\d+\.\d+)').firstMatch(cfg)?.group(1);
    if (ip == null) {
      final out = utf8.decode(
          await client.run('pct exec $id -- hostname -I 2>/dev/null'),
          allowMalformed: true);
      // hostname -I puede traer antes la IP de un puente de Docker (172.17–31.x):
      // se prefiere otra si la hay
      final ips = RegExp(r'(\d+\.\d+\.\d+\.\d+)')
          .allMatches(out)
          .map((m) => m.group(1)!)
          .where((a) => !a.startsWith('127.'))
          .toList();
      bool docker(String a) =>
          RegExp(r'^172\.(1[7-9]|2\d|3[01])\.').hasMatch(a);
      ip = ips.firstWhere((a) => !docker(a),
          orElse: () => ips.isEmpty ? '' : ips.first);
      if (ip.isEmpty) ip = null;
    }
    if (ip == null) {
      throw Exception('no IP in the config and no answer from the container');
    }
    if (!context.mounted) return;
    await openSftpTo(context, (user: 'root', host: ip, port: 22));
  } catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('${Tr.es ? 'No se pudo resolver el LXC' : 'Could not resolve LXC'} $id: $e'),
    ));
  }
}

Future<void> openSftpTo(
  BuildContext context, ({String user, String host, int port}) t) async {
  // Si coincide con un host guardado, se usa tal cual (sus credenciales);
  // si no, se pide la contraseña y se monta una conexión temporal.
  final hosts = await StorageService.getHosts();
  final idx = hosts.indexWhere((h) =>
      h.hostname == t.host && h.port == t.port && h.username == t.user);
  if (!context.mounted) return;
  if (idx >= 0) {
    Navigator.push(context,
        MaterialPageRoute(builder: (_) => SftpScreen(host: hosts[idx])));
    return;
  }
  final pwCtrl = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: kCard,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      title: Text('SFTP ${Tr.es ? 'a' : 'to'} ${t.user}@${t.host}',
          style: const TextStyle(color: kTextPri, fontSize: 16)),
      content: TextField(
        controller: pwCtrl,
        obscureText: true,
        autofocus: true,
        style: const TextStyle(color: kTextPri),
        decoration: InputDecoration(labelText: tr('Password')),
        onSubmitted: (_) => Navigator.pop(ctx, true),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(tr('Cancel'), style: TextStyle(color: kTextSec)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(tr('Connect'),
              style:
                  TextStyle(color: kAccent, fontWeight: FontWeight.w600)),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  final temp = Host(
    name: '${t.user}@${t.host}',
    hostname: t.host,
    port: t.port,
    username: t.user,
  );
  // la contraseña solo vive mientras dura este SFTP (antes se quedaba guardada
  // para siempre con un id nuevo cada vez; las que quedaron las borra
  // StorageService.purgeOrphanPasswords al arrancar)
  if (pwCtrl.text.isNotEmpty) {
    await StorageService.savePassword(temp.id, pwCtrl.text);
  }
  try {
    if (!context.mounted) return;
    await Navigator.push(context,
        MaterialPageRoute(builder: (_) => SftpScreen(host: temp)));
  } finally {
    await StorageService.deletePassword(temp.id);
  }
}
