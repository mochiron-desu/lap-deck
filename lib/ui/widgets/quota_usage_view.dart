import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../../models/connector_models.dart';
import '../../services/calendar_service.dart';
import '../../theme/deck_theme.dart';

/// Color semantics for quota remaining percentage.
Color quotaHealthColor(QuotaBucket bucket) {
  if (bucket.disabled) return DeckColors.mutedText;
  if (bucket.remainingFraction <= 0.15) return DeckColors.error;
  if (bucket.remainingFraction <= 0.40) return DeckColors.warning;
  return DeckColors.healthy;
}

/// Formats a UTC reset timestamp in the user's local timezone.
String formatLocalResetTime(DateTime? utc) {
  if (utc == null) return 'Unknown';
  final local = utc.toLocal();
  final now = DateTime.now();
  final isToday = local.year == now.year &&
      local.month == now.month &&
      local.day == now.day;
  final tomorrow = now.add(const Duration(days: 1));
  final isTomorrow = local.year == tomorrow.year &&
      local.month == tomorrow.month &&
      local.day == tomorrow.day;
  final timePart = DateFormat('h:mm a').format(local);
  if (isToday) return 'Today, $timePart';
  if (isTomorrow) return 'Tomorrow, $timePart';
  return DateFormat('EEE, MMM d · h:mm a').format(local);
}

/// Full visually appealing Antigravity Quota & Credits view (for Connector -> Quota).
class QuotaUsageView extends StatefulWidget {
  final QuotaUsageData? usage;
  final bool isLoading;
  final String? errorMessage;
  final Future<void> Function({bool forceRefresh}) onRefresh;

  const QuotaUsageView({
    super.key,
    required this.usage,
    required this.isLoading,
    this.errorMessage,
    required this.onRefresh,
  });

  @override
  State<QuotaUsageView> createState() => _QuotaUsageViewState();
}

class _QuotaUsageViewState extends State<QuotaUsageView> {
  Timer? _tickTimer;
  DateTime _now = DateTime.now();
  bool _showPolicyInfo = false;

  @override
  void initState() {
    super.initState();
    _tickTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    super.dispose();
  }

  Future<void> _addToCalendar(QuotaGroup group, QuotaBucket bucket) async {
    final resetUtc = bucket.resetTimeUtc;
    if (resetUtc == null) return;
    HapticFeedback.lightImpact();

    final title = 'Antigravity Quota Refresh: ${group.name} (${bucket.shortWindowLabel})';
    final modelsNote = group.models.isNotEmpty
        ? 'Models: ${group.models.join(', ')}\n'
        : '';
    final description =
        '${bucket.name} resets at ${formatLocalResetTime(resetUtc)}.\n$modelsNote${bucket.description}';

    final launched = await CalendarService.addQuotaResetEvent(
      title: title,
      description: description,
      resetTimeUtc: resetUtc,
    );

    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            launched
                ? 'Opened Calendar for ${group.name} (${bucket.shortWindowLabel})'
                : 'Could not open a Calendar app on this device',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final usage = widget.usage;

    if (widget.isLoading && usage == null) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(
                color: DeckColors.primaryAccent,
                strokeWidth: 2.5,
              ),
              SizedBox(height: 16),
              Text(
                'Fetching Antigravity quota...',
                style: TextStyle(color: DeckColors.secondaryText, fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }

    if (usage == null || !usage.ok) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.donut_large_outlined,
                size: 44,
                color: DeckColors.mutedText,
              ),
              const SizedBox(height: 12),
              Text(
                'Quota Unavailable',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const SizedBox(height: 6),
              Text(
                usage?.error ??
                    widget.errorMessage ??
                    'Connect to an online Connector peer to fetch live Antigravity quota.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: DeckColors.secondaryText,
                    ),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: widget.isLoading
                    ? null
                    : () => widget.onRefresh(forceRefresh: true),
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('Retry'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: DeckColors.primaryAccent,
                  foregroundColor: DeckColors.background,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      color: DeckColors.primaryAccent,
      backgroundColor: DeckColors.surfaceElevated,
      onRefresh: () => widget.onRefresh(forceRefresh: true),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          _buildHeaderCard(usage),
          const SizedBox(height: 14),
          if (usage.plan != null) ...[
            _buildPlanCreditsCard(usage.plan!),
            const SizedBox(height: 14),
          ],
          for (final group in usage.groups) ...[
            _buildGroupCard(group),
            const SizedBox(height: 14),
          ],
          if (usage.description.isNotEmpty) _buildPolicyInfoCard(usage.description),
        ],
      ),
    );
  }

  Widget _buildHeaderCard(QuotaUsageData usage) {
    final updatedStr = DateFormat('h:mm:ss a').format(usage.fetchedAt.toLocal());

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: DeckColors.primaryAccent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(
              Icons.bolt_rounded,
              color: DeckColors.primaryAccent,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Antigravity Quota & Credits',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Updated $updatedStr${usage.cached ? ' · cached' : ' · live'}',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: DeckColors.secondaryText,
                        fontSize: 11,
                      ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Force refresh quota',
            onPressed: widget.isLoading
                ? null
                : () => widget.onRefresh(forceRefresh: true),
            icon: widget.isLoading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: DeckColors.primaryAccent,
                    ),
                  )
                : const Icon(
                    Icons.refresh,
                    size: 20,
                    color: DeckColors.primaryAccent,
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlanCreditsCard(QuotaPlanMeta plan) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.workspace_premium_outlined,
                size: 16,
                color: DeckColors.primaryAccent,
              ),
              const SizedBox(width: 6),
              Text(
                plan.planName ?? 'Antigravity Plan',
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const Spacer(),
              if (plan.email != null && plan.email!.isNotEmpty)
                Text(
                  plan.email!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: DeckColors.mutedText,
                        fontSize: 11,
                      ),
                ),
            ],
          ),
          if (plan.monthlyPromptCredits > 0 || plan.monthlyFlowCredits > 0) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                if (plan.monthlyPromptCredits > 0)
                  Expanded(
                    child: _buildMiniCreditStat(
                      'Prompt Credits',
                      '${plan.availablePromptCredits} / ${plan.monthlyPromptCredits}',
                    ),
                  ),
                if (plan.monthlyPromptCredits > 0 && plan.monthlyFlowCredits > 0)
                  const SizedBox(width: 10),
                if (plan.monthlyFlowCredits > 0)
                  Expanded(
                    child: _buildMiniCreditStat(
                      'Flow Credits',
                      '${plan.availableFlowCredits} / ${plan.monthlyFlowCredits}',
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMiniCreditStat(String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: DeckColors.background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 10,
              color: DeckColors.mutedText,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: const TextStyle(
              fontSize: 13,
              color: DeckColors.primaryText,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGroupCard(QuotaGroup group) {
    final isGemini = group.name.toLowerCase().contains('gemini');
    final accent = isGemini ? DeckColors.informational : DeckColors.primaryAccent;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Group title
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  isGemini ? Icons.auto_awesome : Icons.psychology_outlined,
                  color: accent,
                  size: 18,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  group.name,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
              ),
            ],
          ),

          // Models chips
          if (group.models.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: group.models.map((m) {
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: DeckColors.background,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: DeckColors.borderSubtle),
                  ),
                  child: Text(
                    m,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: DeckColors.secondaryText,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                );
              }).toList(),
            ),
          ],

          const SizedBox(height: 14),

          // Buckets
          for (int i = 0; i < group.buckets.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _buildBucketTile(group, group.buckets[i]),
          ],
        ],
      ),
    );
  }

  Widget _buildBucketTile(QuotaGroup group, QuotaBucket bucket) {
    final color = quotaHealthColor(bucket);
    final pctInt = bucket.remainingPct.round();
    final countdown = bucket.formatCountdown(_now);
    final localTime = formatLocalResetTime(bucket.resetTimeUtc);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: DeckColors.background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: bucket.disabled
              ? DeckColors.borderSubtle
              : color.withValues(alpha: 0.3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // Circular arc gauge
              SizedBox(
                width: 54,
                height: 54,
                child: CustomPaint(
                  painter: _QuotaArcPainter(
                    fraction: bucket.disabled ? 0.0 : bucket.remainingFraction,
                    color: color,
                    trackColor: DeckColors.surfaceHighlight,
                  ),
                  child: Center(
                    child: Text(
                      bucket.disabled ? '--' : '$pctInt%',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: bucket.disabled
                            ? DeckColors.mutedText
                            : DeckColors.primaryText,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            bucket.shortWindowLabel,
                            style: Theme.of(context)
                                .textTheme
                                .titleSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: DeckColors.primaryText,
                                ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            bucket.disabled
                                ? 'PAUSED'
                                : (bucket.isDepleted
                                    ? 'DEPLETED'
                                    : (bucket.remainingFraction <= 0.15
                                        ? 'LOW'
                                        : 'ACTIVE')),
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                              color: color,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    // Linear bar
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: bucket.disabled ? 0.0 : bucket.remainingFraction,
                        minHeight: 6,
                        backgroundColor: DeckColors.surfaceHighlight,
                        valueColor: AlwaysStoppedAnimation<Color>(color),
                      ),
                    ),
                    const SizedBox(height: 6),
                    if (bucket.resetTimeUtc != null)
                      Row(
                        children: [
                          Icon(
                            Icons.schedule,
                            size: 13,
                            color: DeckColors.secondaryText,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              'Refreshes in $countdown · $localTime',
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: DeckColors.secondaryText,
                                fontWeight: FontWeight.w500,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      )
                    else
                      Text(
                        bucket.disabled
                            ? 'Paused until weekly limit resets'
                            : 'No refresh timer active',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: DeckColors.mutedText,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),

          // Add to Calendar action row
          if (bucket.resetTimeUtc != null) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton.icon(
                onPressed: () => _addToCalendar(group, bucket),
                icon: const Icon(Icons.event_available_outlined, size: 15),
                label: const Text('Add refresh to Calendar'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: DeckColors.primaryAccent,
                  side: BorderSide(
                    color: DeckColors.primaryAccent.withValues(alpha: 0.45),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  visualDensity: VisualDensity.compact,
                  textStyle: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPolicyInfoCard(String description) {
    return Container(
      decoration: BoxDecoration(
        color: DeckColors.surfaceSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: DeckColors.borderSubtle),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _showPolicyInfo = !_showPolicyInfo),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.info_outline,
                    size: 16,
                    color: DeckColors.secondaryText,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'How Antigravity limits work',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: DeckColors.secondaryText,
                      ),
                    ),
                  ),
                  Icon(
                    _showPolicyInfo ? Icons.expand_less : Icons.expand_more,
                    size: 18,
                    color: DeckColors.mutedText,
                  ),
                ],
              ),
              if (_showPolicyInfo) ...[
                const SizedBox(height: 8),
                Text(
                  description,
                  style: const TextStyle(
                    fontSize: 12,
                    color: DeckColors.secondaryText,
                    height: 1.45,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _QuotaArcPainter extends CustomPainter {
  final double fraction;
  final Color color;
  final Color trackColor;

  _QuotaArcPainter({
    required this.fraction,
    required this.color,
    required this.trackColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) / 2) - 4;
    const strokeWidth = 5.0;

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawCircle(center, radius, trackPaint);

    if (fraction > 0) {
      final valuePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;

      final sweep = 2 * math.pi * fraction.clamp(0.0, 1.0);
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        -math.pi / 2,
        sweep,
        false,
        valuePaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _QuotaArcPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.color != color ||
      oldDelegate.trackColor != trackColor;
}

/// Compact glance card for HomeTab that links straight into Connector -> Quota.
class QuotaGlanceCard extends StatelessWidget {
  final QuotaUsageData? usage;
  final bool isLoading;
  final VoidCallback onTap;

  const QuotaGlanceCard({
    super.key,
    required this.usage,
    required this.isLoading,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final hasData = usage != null && usage!.ok && usage!.groups.isNotEmpty;

    return Material(
      color: DeckColors.surfaceSecondary,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: DeckColors.borderSubtle),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.bolt_rounded,
                    size: 18,
                    color: DeckColors.primaryAccent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Antigravity Quota',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                    ),
                  ),
                  if (isLoading && !hasData)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: DeckColors.primaryAccent,
                      ),
                    )
                  else
                    const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Details',
                          style: TextStyle(
                            fontSize: 12,
                            color: DeckColors.primaryAccent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        SizedBox(width: 2),
                        Icon(
                          Icons.chevron_right,
                          size: 16,
                          color: DeckColors.primaryAccent,
                        ),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (!hasData)
                Text(
                  isLoading
                      ? 'Loading quota status...'
                      : 'Tap to check Gemini & Claude credit limits and reset timers',
                  style: const TextStyle(
                    fontSize: 12,
                    color: DeckColors.secondaryText,
                  ),
                )
              else
                Column(
                  children: [
                    for (int i = 0; i < usage!.groups.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      _buildCompactGroupRow(usage!.groups[i]),
                    ],
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCompactGroupRow(QuotaGroup group) {
    // Pick 5h bucket if active, otherwise weekly bucket
    QuotaBucket? primary;
    QuotaBucket? secondary;
    for (final b in group.buckets) {
      if (b.isFiveHour) primary = b;
      if (b.isWeekly) secondary = b;
    }
    final focus = (primary != null && !primary.disabled)
        ? primary
        : (secondary ?? (group.buckets.isNotEmpty ? group.buckets.first : null));
    if (focus == null) return const SizedBox.shrink();

    final color = quotaHealthColor(focus);
    final shortGroupName =
        group.name.toLowerCase().contains('gemini') ? 'Gemini' : 'Claude / GPT';

    return Row(
      children: [
        SizedBox(
          width: 84,
          child: Text(
            shortGroupName,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: DeckColors.primaryText,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: focus.disabled ? 0.0 : focus.remainingFraction,
              minHeight: 6,
              backgroundColor: DeckColors.surfaceHighlight,
              valueColor: AlwaysStoppedAnimation<Color>(color),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          focus.disabled ? 'Paused' : '${focus.remainingPct.round()}%',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          focus.isFiveHour ? '5h' : 'wk',
          style: const TextStyle(
            fontSize: 10.5,
            color: DeckColors.mutedText,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (focus.resetTimeUtc != null) ...[
          const SizedBox(width: 6),
          Text(
            '· ${focus.formatCountdown()}',
            style: const TextStyle(
              fontSize: 10.5,
              color: DeckColors.secondaryText,
            ),
          ),
        ],
      ],
    );
  }
}
