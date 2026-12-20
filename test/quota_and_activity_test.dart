import 'package:flutter_test/flutter_test.dart';
import 'package:lap_deck/models/connector_models.dart';

void main() {
  test('AgentActivityState deserializes working and idle states from /api/health', () {
    final health = ConnectorHealthData.fromJson({
      'ok': true,
      'hostname': 'work-linux',
      'role': 'main',
      'os': 'linux',
      'agent_activity': {
        'is_working': true,
        'phase': 'editing',
        'label': 'Editing peer.py',
        'current_tool': 'edit: peer.py',
        'source': 'telegram',
        'prompt_preview': 'Fix quota API',
        'conversation_id': 'conv-abc',
        'elapsed_seconds': 75,
      },
    });

    expect(health.agentActivity.isWorking, isTrue);
    expect(health.agentActivity.phase, 'editing');
    expect(health.agentActivity.label, 'Editing peer.py');
    expect(health.agentActivity.sourceLabel, 'Telegram');
    expect(health.agentActivity.elapsedHuman, '1m 15s');

    final idleHealth = ConnectorHealthData.fromJson({
      'ok': true,
      'hostname': 'work-linux',
    });
    expect(idleHealth.agentActivity.isWorking, isFalse);
    expect(idleHealth.agentActivity.phase, 'idle');
  });

  test('QuotaUsageData parses groups, buckets, disabled state, and countdown', () {
    final now = DateTime.utc(2026, 12, 20, 14, 0, 0);
    final usage = QuotaUsageData.fromJson({
      'ok': true,
      'source': 'agy_cli',
      'fetched_at': 1797775200,
      'cached': false,
      'description': 'Shared limits',
      'groups': [
        {
          'name': 'Gemini Models',
          'description': 'Models within this group: Gemini Neon, Gemini Carbon',
          'models': ['Gemini Neon', 'Gemini Carbon'],
          'buckets': [
            {
              'id': 'gemini-5h',
              'name': 'Five Hour Limit Remaining',
              'description': 'Refreshes soon',
              'window': '5h',
              'remaining_fraction': 0.10,
              'remaining_pct': 10.0,
              'reset_time': '2026-12-20T16:45:00Z',
              'disabled': false,
            },
            {
              'id': 'gemini-weekly',
              'name': 'Weekly Limit Remaining',
              'description': 'Weekly pool',
              'window': 'weekly',
              'remaining_fraction': 0.71,
              'remaining_pct': 71.0,
              'reset_time': '2026-12-27T07:00:00Z',
              'disabled': false,
            },
          ],
        },
        {
          'name': 'Claude and GPT models',
          'models': ['Claude Opus 5.5'],
          'buckets': [
            {
              'id': '3p-5h',
              'name': 'Five Hour Limit Remaining',
              'window': '5h',
              'remaining_fraction': 1.0,
              'disabled': true,
            },
          ],
        },
      ],
    });

    expect(usage.ok, isTrue);
    expect(usage.groups.length, 2);
    final g5h = usage.groups.first.buckets.first;
    expect(g5h.isFiveHour, isTrue);
    expect(g5h.remainingPct, 10.0);
    expect(g5h.formatCountdown(now), '2h 45m');
    expect(usage.mostUrgentBucket?.bucket.id, 'gemini-5h');
    expect(usage.groups[1].buckets.first.disabled, isTrue);
  });
}
