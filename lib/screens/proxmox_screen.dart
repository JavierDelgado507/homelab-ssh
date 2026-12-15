import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';

import '../main.dart';
import '../models/host.dart';
import '../services/i18n.dart';
import '../services/lxc_sftp.dart';
import '../services/ssh_connect_service.dart';
import 'terminal_tabs_screen.dart' show TabsHub;

/// Un LXC o VM según `pvesh get /cluster/resources --type vm`
class PveGuest {
  final int vmid;
  final String name;
  final String type; // 'lxc' | 'qemu'
  final String status; // 'running' | 'stopped' | …
  final String node;
  final int mem, maxmem;
  final double cpu; // fracción de los núcleos asignados
  final int maxcpu;
  final int uptime;
  final bool template;

  PveGuest.fromJson(Map<String, dynamic> j)
      : vmid = (j['vmid'] as num).toInt(),
        name = (j['name'] as String?) ?? '',
        type = (j['type'] as String?) ?? 'lxc',
        status = (j['status'] as String?) ?? '',
        node = (j['node'] as String?) ?? '',
        mem = (j['mem'] as num?)?.toInt() ?? 0,
        maxmem = (j['maxmem'] as num?)?.toInt() ?? 0,
        cpu = (j['cpu'] as num?)?.toDouble() ?? 0,
        maxcpu = (j['maxcpu'] as num?)?.toInt() ?? 0,
        uptime = (j['uptime'] as num?)?.toInt() ?? 0,
        template = (j['template'] as num?)?.toInt() == 1;

  bool get isLxc => type == 'lxc';
  bool get running => status == 'running';
  String get label => '${isLxc ? 'LXC' : 'VM'} $vmid';
  String get tool => isLxc ? 'pct' : 'qm';
}

/// Vista de un host Proxmox: sus LXC y VM con estado, y desde cada uno
/// entrar al terminal (`pct enter`), abrir su SFTP o arrancar/apagar/reiniciar.
class ProxmoxScreen extends StatefulWidget {
  final Host host;
  const ProxmoxScreen({super.key, required this.host});

  @override
  State<ProxmoxScreen> createState() => _ProxmoxScreenState();
}

class _ProxmoxScreenState extends State<ProxmoxScreen> {
  SshConnection? _conn;
  List<PveGuest> _guests = [];
  bool _loading = true;
  String? _error;

  SSHClient? get _client => _conn?.client;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _conn?.close();
    super.dispose();
  }

  Future<void> _ensureConn() async {
    if (_conn != null) return;
    _conn = await SshConnectService.connect(
      widget.host,
      onHostkeyMismatch: (h, stored, current) => mounted
          ? SshConnectService.showMismatchDialog(context, h, stored, current)
          : Future.value(false),
    );
  }

  /// Ejecuta en el host y devuelve (código de salida, salida unida)
  Future<(int, String)> _exec(String cmd) async {
    await _ensureConn();
    final session = await _client!.execute(cmd);
    try {
      final out = StringBuffer();
      final a = session.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .forEach(out.write);
      final b = session.stderr
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .forEach(out.write);
      await Future.wait([a, b]);
      await session.done;
      return (session.exitCode ?? -1, out.toString());
    } finally {
      session.close(); // si algo falla a mitad, el canal no se queda abierto
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final (code, out) = await _exec(
          'pvesh get /cluster/resources --type vm --output-format json');
      if (code != 0) throw Exception(out.trim());
      final list = (jsonDecode(out) as List)
          .map((e) => PveGuest.fromJson(e as Map<String, dynamic>))
          .where((g) => !g.template)
          .toList()
        ..sort((a, b) => a.vmid.compareTo(b.vmid));
      if (!mounted) return;
      setState(() {
        _guests = list;
        _loading = false;
      });
    } catch (e) {
      // Conexión rota: la próxima vez se rehace
      _conn?.close();
      _conn = null;
      if (!mounted) return;
      setState(() {
        _error = e is FormatException
            ? tr('Could not read the list (is this a Proxmox host and the user root?)')
            : humanizeSshError(e);
        _loading = false;
      });
    }
  }

  // ── Acciones ───────────────────────────────────────────────────────────────
  void _openTerminal(PveGuest g) {
    final h = widget.host;
    // Mismo id que el host Proxmox: así usa sus credenciales guardadas
    TabsHub.instance.open(Host(
      id: h.id,
      name: '${g.label} · ${g.name}',
      hostname: h.hostname,
      port: h.port,
      username: h.username,
      authType: h.authType,
      keyId: h.keyId,
      jumpHostId: h.jumpHostId,
      group: h.group,
      osId: h.osId,
      startupCmd: 'pct enter ${g.vmid}',
    ));
    Navigator.pop(context);
  }

  Future<void> _openSftp(PveGuest g) async {
    try {
      await _ensureConn();
    } catch (e) {
      _snack(humanizeSshError(e));
      return;
    }
    if (!mounted) return;
    await openLxcSftp(context, _client!, g.vmid);
  }

  Future<void> _power(PveGuest g, String action) async {
    final names = {
      'start': tr('Start'),
      'shutdown': tr('Shut down'),
      'reboot': tr('Reboot'),
    };
    if (action != 'start') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: kCard,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: Text('${names[action]} ${g.label}?',
              style: const TextStyle(color: kTextPri, fontSize: 16)),
          content: Text(
              Tr.es
                  ? '«${g.name}» en ${g.node}. Si el vigilante del homelab lo ve caído sin aviso, puede volver a arrancarlo.'
                  : '"${g.name}" on ${g.node}. A watchdog may start it again if it sees it down unannounced.',
              style: const TextStyle(color: kTextSec)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child:
                  Text(tr('Cancel'), style: const TextStyle(color: kTextSec)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(names[action]!,
                  style: const TextStyle(color: kError)),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }
    final extra = action == 'shutdown' ? ' --timeout 120' : '';
    _snack('${names[action]} ${g.label}…', long: true);
    try {
      final (code, out) = await _exec('${g.tool} $action ${g.vmid}$extra');
      if (!mounted) return;
      ScaffoldMessenger.of(context).removeCurrentSnackBar();
      if (code != 0) {
        _snack('${g.label}: ${out.trim().isEmpty ? 'error $code' : out.trim()}');
      } else {
        _snack('✓ ${g.label}: ${names[action]}');
      }
    } catch (e) {
      _snack(humanizeSshError(e));
    }
    await _load();
  }

  void _snack(String msg, {bool long = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      duration: Duration(seconds: long ? 120 : 4),
    ));
  }

  void _menu(PveGuest g) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: kSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        Widget item(IconData icon, String text, VoidCallback onTap,
                {Color color = kTextPri}) =>
            ListTile(
              leading: Icon(icon, color: color),
              title: Text(text, style: TextStyle(color: color)),
              onTap: () {
                Navigator.pop(ctx);
                onTap();
              },
            );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text('${g.label} · ${g.name}',
                    style: const TextStyle(
                        color: kTextPri, fontWeight: FontWeight.w600)),
                subtitle: Text('${g.node} · ${g.status}',
                    style: const TextStyle(color: kTextSec, fontSize: 12)),
              ),
              const Divider(height: 1, color: kDivider),
              if (g.isLxc && g.running) ...[
                item(Icons.terminal, tr('Open terminal'),
                    () => _openTerminal(g)),
                item(Icons.folder_open_outlined, tr('SFTP'),
                    () => _openSftp(g)),
              ],
              if (!g.running)
                item(Icons.play_arrow, tr('Start'), () => _power(g, 'start'),
                    color: kSuccess),
              if (g.running) ...[
                item(Icons.restart_alt, tr('Reboot'),
                    () => _power(g, 'reboot')),
                item(Icons.power_settings_new, tr('Shut down'),
                    () => _power(g, 'shutdown'),
                    color: kError),
              ],
            ],
          ),
        );
      },
    );
  }

  // ── UI ─────────────────────────────────────────────────────────────────────
  String _fmtMem(int bytes) {
    final g = bytes / (1 << 30);
    return g >= 1 ? '${g.toStringAsFixed(1)} G' : '${(bytes >> 20)} M';
  }

  String _fmtUptime(int s) {
    if (s <= 0) return '';
    final d = s ~/ 86400, h = (s % 86400) ~/ 3600, m = (s % 3600) ~/ 60;
    if (d > 0) return '${d}d ${h}h';
    if (h > 0) return '${h}h ${m}m';
    return '${m}m';
  }

  Widget _tile(PveGuest g) {
    final color = g.running ? kSuccess : kTextSec;
    final memFrac = g.maxmem > 0 ? (g.mem / g.maxmem).clamp(0.0, 1.0) : 0.0;
    return Card(
      color: kCard,
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        // Tocar un LXC encendido = terminal; lo demás abre el menú
        onTap: () =>
            g.isLxc && g.running ? _openTerminal(g) : _menu(g),
        onLongPress: () => _menu(g),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
          child: Row(
            children: [
              Icon(g.isLxc ? Icons.inventory_2_outlined : Icons.computer,
                  color: color, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration:
                            BoxDecoration(color: color, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text('${g.vmid} · ${g.name}',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: kTextPri,
                                fontSize: 15,
                                fontWeight: FontWeight.w600)),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    Text(
                      g.running
                          ? '${(g.cpu * 100).toStringAsFixed(0)} % CPU · '
                              '${_fmtMem(g.mem)} / ${_fmtMem(g.maxmem)} · '
                              '${_fmtUptime(g.uptime)}'
                          : (Tr.es ? 'Parado' : 'Stopped'),
                      style: const TextStyle(color: kTextSec, fontSize: 12),
                    ),
                    if (g.running) ...[
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: memFrac,
                          minHeight: 3,
                          color: memFrac > 0.9 ? kError : kAccent,
                          backgroundColor: kDivider,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.more_vert, color: kTextSec, size: 20),
                onPressed: () => _menu(g),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBg,
      appBar: AppBar(
        title: Text(widget.host.name),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: _loading && _guests.isEmpty
          ? const Center(child: CircularProgressIndicator(color: kAccent))
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: kError)),
                        const SizedBox(height: 12),
                        TextButton(
                            onPressed: _load, child: Text(tr('Retry'))),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  color: kAccent,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                    children: _guests.map(_tile).toList(),
                  ),
                ),
    );
  }
}
