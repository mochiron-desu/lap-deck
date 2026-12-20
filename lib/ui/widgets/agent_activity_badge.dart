import 'package:flutter/material.dart';
import '../../models/connector_models.dart';
import '../../theme/deck_theme.dart';

/// Phase icon + semantic color mapping for live Antigravity agent activity.
({IconData icon, Color color}) agentPhaseStyle(AgentActivityState activity) {
  if (!activity.isWorking) {
    return (icon: Icons.check_circle_outline, color: DeckColors.mutedText);
  }
  return switch (activity.phase.toLowerCase()) {
    'thinking' => (icon: Icons.psychology, color: DeckColors.informational),
    'editing' || 'writing' => (
        icon: Icons.edit_note,
        color: DeckColors.primaryAccent
      ),
    'running_command' => (
        icon: Icons.terminal,
        color: DeckColors.terminalText
      ),
    'reading' => (
        icon: Icons.menu_book_outlined,
        color: DeckColors.informational
      ),
    'searching' => (icon: Icons.search, color: DeckColors.warning),
    'responding' => (icon: Icons.auto_awesome, color: DeckColors.healthy),
    _ => (icon: Icons.build_outlined, color: DeckColors.primaryAccent),
  };
}

/// Animated pulsing dot to signal active agent work.
class _PulsingDot extends StatefulWidget {
  final Color color;
  final double size;

  const _PulsingDot({required this.color, this.size = 8});

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (_, __) {
        final alpha = 0.35 + (_controller.value * 0.65);
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            color: widget.color.withValues(alpha: alpha),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: widget.color.withValues(alpha: alpha * 0.55),
                blurRadius: 6,
                spreadRadius: 1,
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Rich live activity strip shown on Home Target Card and Device Cards.
class AgentActivityBanner extends StatelessWidget {
  final AgentActivityState activity;
  final bool isOnline;
  final VoidCallback? onTap;

  const AgentActivityBanner({
    super.key,
    required this.activity,
    this.isOnline = true,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final style = agentPhaseStyle(activity);
    final working = isOnline && activity.isWorking;

    final bgColor = working
        ? style.color.withValues(alpha: 0.11)
        : DeckColors.background;
    final borderColor = working
        ? style.color.withValues(alpha: 0.38)
        : DeckColors.borderSubtle;

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: borderColor, width: 1),
          ),
          child: Row(
            children: [
              if (working)
                _PulsingDot(color: style.color, size: 8)
              else
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: isOnline ? DeckColors.healthy : DeckColors.mutedText,
                    shape: BoxShape.circle,
                  ),
                ),
              const SizedBox(width: 8),
              Icon(
                style.icon,
                size: 15,
                color: working ? style.color : DeckColors.mutedText,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(
                          working ? 'WORKING' : (isOnline ? 'IDLE' : 'OFFLINE'),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.5,
                            color: working
                                ? style.color
                                : (isOnline
                                    ? DeckColors.secondaryText
                                    : DeckColors.mutedText),
                          ),
                        ),
                        if (working && activity.elapsedHuman.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Text(
                            '· ${activity.elapsedHuman}',
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: DeckColors.secondaryText,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                        if (working && activity.sourceLabel.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: DeckColors.surfaceElevated,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              activity.sourceLabel,
                              style: const TextStyle(
                                fontSize: 9.5,
                                color: DeckColors.secondaryText,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (working) ...[
                      const SizedBox(height: 2),
                      Text(
                        activity.label,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: DeckColors.primaryText,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              if (onTap != null)
                Icon(
                  Icons.chevron_right,
                  size: 16,
                  color: working ? style.color : DeckColors.mutedText,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact pill for tight device rows on HomeTab.
class AgentActivityCompactPill extends StatelessWidget {
  final AgentActivityState activity;

  const AgentActivityCompactPill({super.key, required this.activity});

  @override
  Widget build(BuildContext context) {
    if (!activity.isWorking) return const SizedBox.shrink();
    final style = agentPhaseStyle(activity);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: style.color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: style.color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _PulsingDot(color: style.color, size: 6),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              activity.label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: style.color,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
