import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'app_services.dart';

class DevicesPage extends StatefulWidget {
  const DevicesPage({super.key, required this.services});
  final AppServices services;

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  List<AccountDevice> _devices = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final devices = await widget.services.loadDevices();
      if (mounted) setState(() => _devices = devices);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is AccountError
              ? error.message
              : 'Could not load devices. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _revoke(AccountDevice device) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Revoke ${device.name}?'),
        content: const Text(
          'This device will need to sign in again before it can sync. Its cached notes and offline edits remain on that device.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Revoke device'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await widget.services.revokeDevice(device.id);
      if (mounted) await _load();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is AccountError
              ? error.message
              : 'Could not revoke this device. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _date(DateTime value) =>
      DateFormat('d MMM yyyy, HH:mm').format(value.toLocal());

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Signed-in devices')),
    body: ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const Text(
          'Revoke a lost or retired device to stop its access to your account. Cached notes remain on that device.',
        ),
        const SizedBox(height: 16),
        if (_loading) const Center(child: CircularProgressIndicator()),
        if (_error != null)
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        for (final device in _devices)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(device.name),
            subtitle: Text(
              'Signed in ${_date(device.createdAt)}'
              '${device.lastUsedAt.millisecondsSinceEpoch > 0 ? '\nLast connected ${_date(device.lastUsedAt)}' : ''}',
            ),
            isThreeLine: device.lastUsedAt.millisecondsSinceEpoch > 0,
            trailing: device.current
                ? const Text('This device')
                : TextButton(
                    onPressed: _loading ? null : () => _revoke(device),
                    child: const Text('Revoke'),
                  ),
          ),
        if (!_loading && _error == null && _devices.isEmpty)
          const Text('No signed-in devices.'),
        TextButton(
          onPressed: _loading ? null : _load,
          child: const Text('Refresh'),
        ),
      ],
    ),
  );
}
