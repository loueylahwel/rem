import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'relay_client.dart';
import 'util.dart';

/// One saved command: a button label and what it runs on the PC.
class QuickCommand {
  QuickCommand(this.name, this.command);

  final String name;
  final String command;

  Map<String, String> toJson() => {'name': name, 'command': command};

  static QuickCommand? fromJson(Object? j) {
    if (j is! Map) return null;
    final name = '${j['name'] ?? ''}'.trim();
    final command = '${j['command'] ?? ''}'.trim();
    if (name.isEmpty || command.isEmpty) return null;
    return QuickCommand(name, command);
  }
}

/// The dashboard's Quick commands: the user's own terminal commands as
/// buttons, run on the PC with one tap (sys.exec, like the Terminal page).
/// Long-press a button to edit or delete it. Saved on the phone, per PC.
class QuickCommandsCard extends StatefulWidget {
  const QuickCommandsCard({
    super.key,
    required this.client,
    required this.pcKey,
  });

  final RelayClient? client;

  /// Which PC these commands belong to (each PC has its own).
  final String pcKey;

  @override
  State<QuickCommandsCard> createState() => _QuickCommandsCardState();
}

class _QuickCommandsCardState extends State<QuickCommandsCard> {
  List<QuickCommand> _commands = [];
  String? _running;

  String get _prefsKey => 'quick_commands:${widget.pcKey}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(QuickCommandsCard old) {
    super.didUpdateWidget(old);
    if (old.pcKey != widget.pcKey) _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    var list = <QuickCommand>[];
    if (raw != null) {
      try {
        list = (jsonDecode(raw) as List)
            .map(QuickCommand.fromJson)
            .whereType<QuickCommand>()
            .toList();
      } catch (_) {}
    }
    if (mounted) setState(() => _commands = list);
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(_commands.map((c) => c.toJson()).toList()),
    );
  }

  Future<void> _run(QuickCommand c) async {
    final client = widget.client;
    if (client == null || !client.isConnected) {
      showMessage(context, 'Not connected');
      return;
    }
    setState(() => _running = c.name);
    try {
      final data = await client.request('sys.exec', {
        'command': c.command,
        'timeout': 60,
      });
      if (!mounted) return;
      final code = (data['code'] as num?)?.toInt() ?? 0;
      final out = '${data['stderr'] ?? ''}'.trim().isNotEmpty
          ? '${data['stderr']}'.trim()
          : '${data['stdout'] ?? ''}'.trim();
      final firstLine = out.split('\n').first;
      showMessage(
        context,
        code == 0
            ? (firstLine.isEmpty ? '${c.name}: done' : '${c.name}: $firstLine')
            : '${c.name} failed ($code)${firstLine.isEmpty ? '' : ': $firstLine'}',
      );
    } catch (e) {
      // A command that shuts the PC down ends the connection before it
      // can answer: that is not a failure worth an error popup.
      if (mounted) showMessage(context, '${c.name}: sent ($e)');
    } finally {
      if (mounted) setState(() => _running = null);
    }
  }

  Future<void> _edit({int? index}) async {
    final existing = index == null ? null : _commands[index];
    final result = await showDialog<_EditResult>(
      context: context,
      builder: (_) => _EditDialog(existing: existing),
    );
    if (result == null || !mounted) return;
    setState(() {
      if (result.delete) {
        if (index != null) _commands.removeAt(index);
      } else if (index == null) {
        _commands.add(result.command!);
      } else {
        _commands[index] = result.command!;
      }
    });
    await _save();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Quick commands',
                      style: theme.textTheme.titleSmall),
                ),
                IconButton(
                  tooltip: 'Add a command',
                  icon: const Icon(Icons.add),
                  onPressed: () => _edit(),
                ),
              ],
            ),
            if (_commands.isEmpty)
              Text(
                'Save commands you run often (a shutdown shortcut, a '
                'script) as buttons: one tap runs them on the PC.',
                style: theme.textTheme.bodySmall,
              )
            else ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < _commands.length; i++)
                    GestureDetector(
                      onLongPress: () => _edit(index: i),
                      child: FilledButton.tonalIcon(
                        onPressed: _running == null
                            ? () => _run(_commands[i])
                            : null,
                        icon: _running == _commands[i].name
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.play_arrow),
                        label: Text(_commands[i].name),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text('Long-press a button to edit or delete it.',
                  style: theme.textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }
}

class _EditResult {
  _EditResult.save(this.command) : delete = false;
  _EditResult.delete()
      : command = null,
        delete = true;

  final QuickCommand? command;
  final bool delete;
}

class _EditDialog extends StatefulWidget {
  const _EditDialog({this.existing});

  final QuickCommand? existing;

  @override
  State<_EditDialog> createState() => _EditDialogState();
}

class _EditDialogState extends State<_EditDialog> {
  late final _name = TextEditingController(text: widget.existing?.name);
  late final _command = TextEditingController(text: widget.existing?.command);

  @override
  void dispose() {
    _name.dispose();
    _command.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final valid =
        _name.text.trim().isNotEmpty && _command.text.trim().isNotEmpty;
    return AlertDialog(
      title: Text(widget.existing == null ? 'New command' : 'Edit command'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            maxLength: 24,
            decoration: const InputDecoration(labelText: 'Button name'),
            onChanged: (_) => setState(() {}),
          ),
          TextField(
            controller: _command,
            minLines: 1,
            maxLines: 4,
            style: const TextStyle(fontFamily: 'monospace'),
            decoration: const InputDecoration(
              labelText: 'Command',
              hintText: r'start "" "%USERPROFILE%\Desktop\Shut down.lnk"',
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
      actions: [
        if (widget.existing != null)
          TextButton(
            onPressed: () => Navigator.pop(context, _EditResult.delete()),
            child: const Text('Delete'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: valid
              ? () => Navigator.pop(
                    context,
                    _EditResult.save(QuickCommand(
                        _name.text.trim(), _command.text.trim())),
                  )
              : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}
